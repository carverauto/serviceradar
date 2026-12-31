defmodule ServiceRadar.Observability.SnmpCommunityScrubWorker do
  @moduledoc """
  Redacts the SNMP communities in stored rows after migration.

  An SNMP community is a device credential. Ingestion removes it from every trap
  before the trap is stored; this job redacts it in the rows that an earlier
  release stored with it. A migration enqueues the job, and it needs no operator
  step. It covers the tables of `SnmpCommunityScrub.Target` in CNPG and, when the
  deployment has one, in the warehouse. CNPG is covered in both cases, because it
  keeps the rows from before a warehouse was enabled.

  The job preserves row IDs and timestamps. It can rewrite incident grouping
  and delivery keys. See `SnmpCommunityScrub.Target` for the affected fields.

  ## When it starts

  A node of an earlier release can still store a community. The job starts once
  every connected core node has this module's `version/0`, and an hour has passed
  since one without it was last seen. While a node does not answer, the job waits.
  When the deployment has a warehouse, the job also waits until it answers and has
  the schema of this release.

  ## When it ends

  The job repeats the whole pass until one changes nothing, leaves nothing behind
  and saw no node that lacked `version/0` or did not answer. That pass is the check
  that no community is left. Rows that hold a community and could not be written
  are counted in the log, and the job tries again a day later. When two passes in a
  row change nothing and leave as many rows, as with a text that is too long for its
  column after the redaction, one last pass redacts every row that can be written,
  also those that were left because they identify a copy. Then the job ends.

  Some rows can hold a community, but nothing tells whether they do: the trap whose
  text or group key they repeat is no longer stored, or a text is too large to read.
  If verification leaves unchecked or unwritten rows, the job reports their
  counts and ends as cancelled. A permanent read failure or repeated timeouts
  reading the warehouse schema, alert rules or notification routes also cancel
  the job with incomplete coverage.
  Reapplying the migration enqueues a new job.

  ## Load and restarts

  The worker checks its time budget between pages. A completed copy sweep
  can extend the usual ten-minute budget up to forty minutes. The worker
  checkpoints progress in the job arguments so another run can resume.
  If another node advances the checkpoint, the current run stops. Logs and
  arguments hold counts and positions, never text of a row. A run that fails is
  repeated; the limit is high because the job can take weeks.
  """

  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 1_000,
    unique: [period: :infinity, fields: [:worker], states: :incomplete]

  import Ecto.Query, only: [from: 2]

  alias ServiceRadar.Analytics.StarRocks.Destination
  alias ServiceRadar.Observability.SnmpCommunityScrub.Pass
  alias ServiceRadar.Observability.SnmpCommunityScrub.Postgres
  alias ServiceRadar.Observability.SnmpCommunityScrub.Target
  alias ServiceRadar.Observability.SnmpCommunityScrub.Warehouse
  alias ServiceRadar.ProcessRegistry
  alias ServiceRadar.Repo

  require Logger

  @version 1
  @rpc_timeout_ms 5_000
  @settle_seconds 3_600
  @retry_seconds 300
  @settings_attempts 3
  @unresolved_seconds 86_400
  @run_ms 600_000
  # A finished sweep for copies is worth the rows that can be written after it.
  @longest_run_ms 2_400_000
  @pause_seconds 60

  @doc "Shows other core nodes that this node stores no community."
  @spec version() :: pos_integer()
  def version, do: @version

  @impl Oban.Worker
  def perform(%Oban.Job{} = job), do: run(job)

  @doc """
  Runs the job until it has to wait or ends.

  Tests replace what is outside of the job: `:core_nodes` and `:multicall` (the
  other core nodes), `:now`, `:warehouse?`, `:warehouse_query`, `:page_rows` and
  `:run_ms`.
  """
  @spec run(Oban.Job.t(), keyword()) ::
          :ok | {:snooze, pos_integer()} | {:cancel, String.t()} | {:error, term()}
  def run(job, opts \\ []) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    opts = Keyword.put_new_lazy(opts, :warehouse?, &Destination.enabled?/0)

    with {:ok, job} <- begin(job, now),
         {:ok, job} <- check_nodes(job, now, opts),
         :ok <- settled(job, now),
         :ok <- warehouse_ready(job, opts),
         {:ok, names} <- read(job, &Postgres.group_names/1, "the alert rules", opts),
         {:ok, templates} <- read(job, &Postgres.key_templates/1, "the notification routes", opts),
         {:ok, job} <- checkpoint(job, Map.delete(job.args, "settings_timeouts")) do
      work(job, Keyword.merge(opts, group_names: names, key_templates: templates))
    end
  end

  defp begin(%{args: %{"settled_at" => _}} = job, _now), do: {:ok, job}

  defp begin(job, now) do
    args =
      Map.merge(Pass.new_position(), %{
        "settled_at" => settled_at(now),
        "stale" => false,
        "left" => 0,
        "last" => false
      })

    with {:ok, _job} <- checkpoint(job, args) do
      Logger.info("SNMP community scrub starts in an hour")
      {:snooze, @retry_seconds}
    end
  end

  # A pass that has begun keeps its place, but it is not the final check any more.
  defp check_nodes(job, now, opts) do
    case node_releases(opts) do
      :current ->
        {:ok, job}

      :earlier ->
        wait(
          job,
          %{"settled_at" => settled_at(now), "stale" => not is_nil(job.args["target"])},
          "a core node of an earlier release is connected"
        )

      :unknown ->
        wait(job, %{"stale" => true}, "a core node does not answer")
    end
  end

  defp wait(job, changes, reason) do
    with {:ok, _job} <- checkpoint(job, Map.merge(job.args, changes)) do
      Logger.info("SNMP community scrub waits: #{reason}")
      {:snooze, @retry_seconds}
    end
  end

  defp settled(job, now) do
    case DateTime.diff(parse_time(job.args["settled_at"]), now) do
      wait when wait > 0 -> {:snooze, min(wait, @retry_seconds)}
      _settled -> :ok
    end
  end

  defp warehouse_ready(job, opts) do
    if opts[:warehouse?] do
      case read(job, &Warehouse.ready/1, "the warehouse schema", opts) do
        {:ok, true} ->
          :ok

        {:ok, false} ->
          Logger.info("SNMP community scrub waits: the warehouse is not ready")
          {:snooze, @retry_seconds}

        other ->
          other
      end
    else
      :ok
    end
  end

  # Unlike table scans, these reads cannot be retried with a smaller range.
  defp read(job, settings, name, opts) do
    attempts = Map.get(job.args, "settings_timeouts", 0) + 1

    case settings.(opts) do
      {:error, :too_long} when attempts < @settings_attempts ->
        with {:ok, _job} <- checkpoint(job, Map.put(job.args, "settings_timeouts", attempts)) do
          Logger.warning("SNMP community scrub waits: reading #{name} timed out")
          {:snooze, @retry_seconds}
        end

      {:error, reason} ->
        read_failed(name, reason)

      {:ok, _values} = result ->
        result
    end
  end

  defp read_failed(name, :unavailable) do
    Logger.warning("SNMP community scrub waits: #{name} is unavailable")
    {:snooze, @retry_seconds}
  end

  defp read_failed(name, reason) do
    result = "coverage incomplete: reading #{name} failed with #{reason}"
    Logger.warning("SNMP community scrub ended: #{result}")
    {:cancel, result}
  end

  defp work(job, opts) do
    # A node of an earlier release can store rows until shortly before this time. It may have
    # stopped at any moment after it was last seen.
    before = job.args["settled_at"] |> parse_time() |> DateTime.to_naive()
    opts = Keyword.put(opts, :last?, job.args["last"])
    pass = Pass.resume(job.args, Target.all(opts[:warehouse?]), before, opts)
    started = System.monotonic_time(:millisecond)
    run_ms = Keyword.get(opts, :run_ms, @run_ms)

    work(job, pass, %{
      latest: started + max(run_ms, @longest_run_ms),
      stop: started + run_ms,
      run_ms: run_ms
    })
  end

  defp work(job, %{target: nil}, _limits), do: end_pass(job, job.args)

  defp work(job, pass, limits) do
    with {:ok, next} <- Pass.step(pass),
         {:ok, job} <- checkpoint(job, Map.merge(job.args, Pass.position(next))) do
      now = System.monotonic_time(:millisecond)

      limits =
        if next.swept == pass.swept,
          do: limits,
          else: %{limits | stop: min(now + limits.run_ms, limits.latest)}

      # A page that was only read is lost with the run. A smaller retry is checkpointed.
      saved? =
        is_nil(next.page) or next.sweep != pass.sweep or
          next.opts[:write_rows] != pass.opts[:write_rows]

      if next.target && now >= limits.stop && saved?,
        do: {:snooze, @pause_seconds},
        else: work(job, next, limits)
    else
      {:error, :taken_over} = error ->
        error

      {:error, reason} ->
        # A sweep for copies reads other tables than the pass.
        target = (pass.page && pass.sweep && pass.sweep.target) || pass.target
        read_failed(target.name, reason)
    end
  end

  # A row that this pass could not read is not found again: its trap is redacted now.
  defp end_pass(
         _job,
         %{"last" => true, "stale" => false, "unresolved" => left, "unchecked" => unchecked} =
           args
       )
       when left > 0 or unchecked > 0, do: end_unfinished(args)

  # The pass before changed nothing either and left as many rows.
  defp end_pass(job, %{"changed" => 0, "stale" => false, "unresolved" => left, "left" => left})
       when left > 0 do
    Logger.warning(
      "SNMP community scrub: #{left} rows still could not be redacted; starting the last pass"
    )

    new_pass(job, @pause_seconds, true)
  end

  defp end_pass(job, %{"unresolved" => unresolved, "changed" => changed}) when unresolved > 0 do
    Logger.warning(
      "SNMP community scrub is not finished: #{changed} rows redacted, " <>
        "#{unresolved} could not be redacted; next pass in a day"
    )

    new_pass(job, @unresolved_seconds)
  end

  defp end_pass(job, %{"changed" => changed, "stale" => stale}) when changed > 0 or stale do
    Logger.info("SNMP community scrub: #{changed} rows redacted; checking in an hour")
    new_pass(job, @settle_seconds)
  end

  defp end_pass(_job, %{"unchecked" => 0}) do
    Logger.info("SNMP community scrub finished: found no stored row that holds a community")
  end

  defp end_pass(_job, args), do: end_unfinished(args)

  defp end_unfinished(%{"unresolved" => unresolved, "unchecked" => unchecked}) do
    result =
      "found no other stored row that holds a community, but #{unresolved} rows could not be " <>
        "written and #{unchecked} rows could not be checked"

    Logger.warning("SNMP community scrub ended: #{result}")
    {:cancel, result}
  end

  defp new_pass(job, seconds, last? \\ false) do
    # Only a pass that changed nothing says how many rows no later one can write.
    left =
      if job.args["changed"] == 0 and not job.args["stale"], do: job.args["unresolved"], else: 0

    changes = %{"stale" => false, "left" => left, "last" => last?}
    args = job.args |> Map.merge(Pass.new_position()) |> Map.merge(changes)
    with {:ok, _job} <- checkpoint(job, args), do: {:snooze, seconds}
  end

  defp node_releases(opts) do
    nodes = Keyword.get_lazy(opts, :core_nodes, &ProcessRegistry.core_nodes/0)
    multicall = Keyword.get(opts, :multicall, &:erpc.multicall/5)
    answers = multicall.(nodes, __MODULE__, :version, [], @rpc_timeout_ms)

    cond do
      Enum.any?(answers, &earlier_release?/1) -> :earlier
      Enum.all?(answers, &match?({:ok, _version}, &1)) -> :current
      true -> :unknown
    end
  end

  defp earlier_release?({:ok, version}), do: version < @version
  defp earlier_release?({:error, {:exception, :undef, _stack}}), do: true
  defp earlier_release?(_no_answer), do: false

  defp settled_at(now),
    do: now |> DateTime.shift(second: @settle_seconds) |> DateTime.to_iso8601()

  defp parse_time(text) do
    {:ok, time, _offset} = DateTime.from_iso8601(text)
    time
  end

  # Writes nothing when the position is the same, as after a page was only read.
  defp checkpoint(%{args: args} = job, args), do: {:ok, job}

  defp checkpoint(job, args) do
    query = from(j in Oban.Job, where: j.id == ^job.id and j.args == ^job.args)

    case Repo.update_all(query, set: [args: args]) do
      {1, _} -> {:ok, %{job | args: args}}
      {0, _} -> {:error, :taken_over}
    end
  end
end
