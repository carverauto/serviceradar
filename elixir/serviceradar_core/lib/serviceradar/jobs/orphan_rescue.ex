defmodule ServiceRadar.Jobs.OrphanRescue do
  @moduledoc """
  Finds jobs that are `executing` in the database although nothing runs them,
  and makes them runnable again.

  A server that stops leaves the rows of the jobs it was running `executing`.
  A worker whose `unique` covers `executing` cannot be enqueued again until such
  a row is dealt with. Age cannot tell a dead run from a slow one, so this goes
  by the server instead: `oban_jobs.attempted_by` names the node and the queue
  producer that took the job, and `oban_server_heartbeats` says when each node
  started and when it was last seen.

  Two cases, called by `ServiceRadar.Jobs.ServerHeartbeat`:

    * `hand_back/4`: this server has stopped running jobs and returns its own.
      It knows which producers were its own, so nothing is inferred. The attempt
      is not charged, because stopping a server is not the job's failure.
    * `rescue_lost/3`: another server is gone, or came back under the same name.
      The attempt is charged, so a job that takes its server down does not do so
      forever. A job without attempts left is discarded.

  A server writes its heartbeat when it starts to take jobs. A node without a row
  therefore ran a version from before the heartbeat, and its jobs count as lost
  after an hour.

  Oban matches `attempted_at` when it records the result of a run. A server that
  was cut off and still finishes its run therefore cannot overwrite the next one.
  """

  import Ecto.Query, only: [from: 2]

  alias Oban.Job

  @heartbeats "oban_server_heartbeats"
  @forget_after_seconds 86_400
  @lost_without_heartbeat_seconds 3_600

  @type job_ref :: %{
          id: pos_integer(),
          worker: String.t(),
          queue: String.t(),
          attempt: non_neg_integer(),
          max_attempts: pos_integer(),
          node: String.t() | nil
        }

  defmacrop db_now, do: quote(do: fragment("timezone('UTC', clock_timestamp())"))

  defmacrop ago_seconds(seconds) do
    quote do
      fragment(
        "timezone('UTC', clock_timestamp()) - make_interval(secs => ?::int)",
        unquote(seconds)
      )
    end
  end

  defmacrop add_error(job, reason) do
    quote do
      fragment(
        "? || jsonb_build_object('attempt', ?, 'at', now(), 'error', ?::text)",
        unquote(job).errors,
        unquote(job).attempt,
        ^unquote(reason)
      )
    end
  end

  @doc """
  Records that `node` is alive.

  `started_at` comes from the clock of the node, as does the `attempted_at` it is
  compared with. The first beat of a server replaces the start of the server that
  had its name before. Later beats only move it back, which corrects the value
  after a clock step, and when two live servers share a name.
  """
  @spec beat(module(), String.t(), {String.t(), DateTime.t()}, keyword()) :: :ok
  def beat(repo, prefix, {node, started_at}, opts \\ []) do
    {first?, opts} = Keyword.pop(opts, :first?, false)

    started =
      if first?,
        do: "EXCLUDED.started_at",
        else: "LEAST(heartbeat.started_at, EXCLUDED.started_at)"

    repo.query!(
      """
      INSERT INTO #{table(prefix)} AS heartbeat (node, started_at, last_seen)
      VALUES ($1, $2, timezone('UTC', clock_timestamp()))
      ON CONFLICT (node)
      DO UPDATE SET started_at = #{started}, last_seen = EXCLUDED.last_seen
      """,
      [node, DateTime.to_naive(started_at)],
      opts
    )

    :ok
  end

  @doc """
  Returns to `available` the jobs that `producers` of `node` left `executing`.

  Call it only once the Oban instance of these producers has stopped.
  """
  @spec hand_back(module(), String.t(), {String.t(), [String.t()]}, keyword()) :: [job_ref()]
  def hand_back(repo, prefix, {node, producers}, opts \\ []) do
    reason =
      "the server #{node} stopped while this job ran; returned without charging the attempt"

    {_count, jobs} =
      repo.update_all(
        from(j in Job,
          where: j.state == "executing",
          where: fragment("?[1]", j.attempted_by) == ^node,
          where: fragment("?[2]", j.attempted_by) in ^producers,
          update: [
            set: [
              state: "available",
              max_attempts: fragment("GREATEST(?, ?) + 1", j.max_attempts, j.attempt),
              errors: add_error(j, reason)
            ]
          ],
          select: %{
            id: j.id,
            worker: j.worker,
            queue: j.queue,
            attempt: j.attempt,
            max_attempts: j.max_attempts,
            node: ^node
          }
        ),
        [],
        Keyword.put(opts, :prefix, prefix)
      )

    jobs
  end

  @doc """
  Takes the `executing` jobs of lost servers away from them.

  A server is lost when it was last seen more than `lost_after` seconds ago. A
  server that has been up for that long also proves that jobs taken under its name
  before it started are not running: a second live server with that name would have
  moved `started_at` back by now (see `beat/4`).

  A node that never wrote a heartbeat cannot be judged that way. Its jobs are taken
  an hour after they started.

  Safe to run on several servers at once: each row goes to the one that locks it.
  """
  @spec rescue_lost(module(), String.t(), pos_integer()) ::
          {:ok, %{available: [job_ref()], discarded: [job_ref()]}} | {:error, term()}
  def rescue_lost(repo, prefix, lost_after) do
    repo.transaction(fn ->
      {discarded, available} =
        repo
        |> lock_orphans(prefix, lost_after)
        |> Enum.split_with(&(&1.attempt >= &1.max_attempts))

      retry(repo, prefix, available)
      discard(repo, prefix, discarded)
      forget_old_servers(repo, prefix)

      %{available: available, discarded: discarded}
    end)
  end

  defp lock_orphans(repo, prefix, lost_after) do
    repo.all(
      from(j in Job,
        left_join: h in @heartbeats,
        on: h.node == fragment("?[1]", j.attempted_by),
        where: j.state == "executing",
        where:
          h.last_seen < ago_seconds(^lost_after) or
            (h.started_at < ago_seconds(^lost_after) and j.attempted_at < h.started_at) or
            (is_nil(h.node) and j.attempted_at < ago_seconds(^@lost_without_heartbeat_seconds)),
        order_by: j.id,
        lock: fragment("FOR UPDATE OF ? SKIP LOCKED", j),
        select: %{
          id: j.id,
          worker: j.worker,
          queue: j.queue,
          attempt: j.attempt,
          max_attempts: j.max_attempts,
          node: fragment("?[1]", j.attempted_by)
        }
      ),
      prefix: prefix
    )
  end

  defp retry(_repo, _prefix, []), do: :ok

  defp retry(repo, prefix, jobs) do
    reason = "the server running this job is gone; the attempt counts"

    repo.update_all(
      from(j in executing(jobs),
        update: [set: [state: "available", errors: add_error(j, reason)]]
      ),
      [],
      prefix: prefix
    )
  end

  defp discard(_repo, _prefix, []), do: :ok

  defp discard(repo, prefix, jobs) do
    reason = "the server running this job is gone, and this was its last attempt"

    repo.update_all(
      from(j in executing(jobs),
        update: [
          set: [state: "discarded", discarded_at: db_now(), errors: add_error(j, reason)]
        ]
      ),
      [],
      prefix: prefix
    )
  end

  defp executing(jobs) do
    ids = Enum.map(jobs, & &1.id)
    from(j in Job, where: j.id in ^ids and j.state == "executing")
  end

  # A server name that is not used again would otherwise stay for good.
  defp forget_old_servers(repo, prefix) do
    repo.query!(
      """
      DELETE FROM #{table(prefix)} AS heartbeat
      WHERE last_seen < timezone('UTC', clock_timestamp()) - make_interval(secs => $1)
        AND NOT EXISTS (
          SELECT 1 FROM "#{prefix}".oban_jobs AS job
          WHERE job.state = 'executing' AND job.attempted_by[1] = heartbeat.node
        )
      """,
      [@forget_after_seconds]
    )
  end

  defp table(prefix), do: ~s("#{prefix}".#{@heartbeats})
end
