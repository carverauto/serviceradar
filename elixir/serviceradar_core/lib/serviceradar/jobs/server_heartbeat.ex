defmodule ServiceRadar.Jobs.ServerHeartbeat do
  @moduledoc """
  Reports that this server runs background jobs, returns them when it stops, and
  rescues those of servers that are gone.

  Every application that runs Oban starts it directly before Oban. A supervisor
  stops its children in reverse order, so `terminate/2` runs after Oban has
  waited for its jobs, killed the rest and stopped. What is still `executing`
  for a producer of this instance is then a job nothing runs, and goes back to
  `available` (`ServiceRadar.Jobs.OrphanRescue.hand_back/4`).

  It is a process and not a job on purpose: a rescuer that waits in a queue is
  stuck behind the job it should rescue.

  ## When another server counts as lost

  Every server writes a heartbeat twice a minute. One that was not seen for two
  minutes is lost. A database outage makes every heartbeat old at once, so a
  server judges others only after its own heartbeats have gone through for that
  long without a gap.

  Heartbeats use `ServiceRadar.ControlRepo` where it runs, so that jobs that
  occupy the general pool do not make their own server look dead.
  """

  use GenServer

  alias ServiceRadar.ControlRepo
  alias ServiceRadar.Jobs.JobHealthMonitor
  alias ServiceRadar.Jobs.OrphanRescue

  require Logger

  @interval_ms 30_000
  @lost_after_seconds 120
  @query_timeout_ms 5_000

  # Kubernetes gives the pod at least 15 seconds beyond Oban's own wait
  # (helm/serviceradar/templates/core.yaml). Returning jobs has to fit in there.
  @stop_timeout_ms 10_000

  @doc """
  Options: `:oban`, the configuration Oban is started with. Tests may set
  `:interval_ms`, `:lost_after_seconds` and `:name`.
  """
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  def child_spec(opts) do
    %{
      id: Keyword.get(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]},
      shutdown: @stop_timeout_ms
    }
  end

  @impl GenServer
  def init(opts) do
    # Without this, terminate/2 does not run when the supervisor stops us.
    Process.flag(:trap_exit, true)

    conf = opts |> Keyword.fetch!(:oban) |> Oban.Config.new()
    producers = :ets.new(__MODULE__, [:set, :public, write_concurrency: true])

    state = %{
      conf: conf,
      producers: producers,
      handler: {__MODULE__, conf.name},
      started_at: started_at(conf.name),
      interval_ms: Keyword.get(opts, :interval_ms, @interval_ms),
      lost_after: Keyword.get(opts, :lost_after_seconds, @lost_after_seconds),
      first?: true,
      last_beat: nil,
      unbroken_since: nil
    }

    attach(state)
    known_producers(state)

    {:ok, state, {:continue, :beat}}
  end

  @impl GenServer
  def handle_continue(:beat, state), do: handle_info(:beat, state)

  @impl GenServer
  def handle_info(:beat, state) do
    Process.send_after(self(), :beat, state.interval_ms)

    state = beat(state)
    if can_judge_others?(state), do: rescue_lost(state)

    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, state) do
    :telemetry.detach(state.handler)

    # After a crash of this process alone, Oban still runs these jobs.
    if Oban.Registry.whereis(state.conf.name) == nil, do: hand_back(state)

    :ok
  end

  @doc false
  # Runs in the producer, before it takes jobs.
  def note_producer(_event, _measurements, %{conf: %{name: name}, meta: meta}, %{name: name} = to) do
    :ets.insert(to.producers, {meta.uuid})
  end

  def note_producer(_event, _measurements, _metadata, _config), do: :ok

  defp attach(state) do
    :telemetry.detach(state.handler)

    :telemetry.attach(
      state.handler,
      [:oban, :engine, :fetch_jobs, :start],
      &__MODULE__.note_producer/4,
      %{name: state.conf.name, producers: state.producers}
    )
  end

  # Producers that were already there when this process was restarted.
  defp known_producers(%{conf: conf, producers: producers}) do
    if Oban.Registry.whereis(conf.name) do
      for %{uuid: uuid} <- Oban.check_all_queues(conf.name), do: :ets.insert(producers, {uuid})
    end
  catch
    :exit, _reason -> :ok
  end

  # The time this process first started on this VM. Oban starts after it, so no
  # job of this server is older. A restart of this process must not move it.
  defp started_at(name) do
    key = {__MODULE__, :started_at, name}

    with nil <- :persistent_term.get(key, nil) do
      now = DateTime.utc_now()
      :persistent_term.put(key, now)
      now
    end
  end

  defp beat(%{conf: conf} = state) do
    now = System.monotonic_time(:millisecond)
    started_at = Enum.min([state.started_at, DateTime.utc_now()], DateTime)

    OrphanRescue.beat(repo(conf), conf.prefix, {conf.node, started_at},
      first?: state.first?,
      timeout: @query_timeout_ms
    )

    gap? = state.last_beat == nil or now - state.last_beat > 3 * state.interval_ms

    %{
      state
      | first?: false,
        started_at: started_at,
        last_beat: now,
        unbroken_since: if(gap?, do: now, else: state.unbroken_since)
    }
  rescue
    error ->
      Logger.warning("Failed to record the heartbeat of this server",
        reason: Exception.message(error)
      )

      %{state | last_beat: nil}
  catch
    :exit, reason ->
      Logger.warning("Failed to record the heartbeat of this server", reason: inspect(reason))
      %{state | last_beat: nil}
  end

  defp can_judge_others?(%{last_beat: nil}), do: false

  defp can_judge_others?(state) do
    state.last_beat - state.unbroken_since >= state.lost_after * 1_000
  end

  defp rescue_lost(%{conf: conf, lost_after: lost_after}) do
    case OrphanRescue.rescue_lost(repo(conf), conf.prefix, lost_after) do
      {:ok, %{available: [], discarded: []}} ->
        :ok

      {:ok, %{available: available, discarded: discarded}} ->
        Logger.warning(
          "Took background jobs over from servers that are gone " <>
            "retry=[#{describe(available)}] discarded=[#{describe(discarded)}]"
        )

        for job <- available ++ discarded do
          JobHealthMonitor.interrupted(job.worker, "its server #{job.node} is gone")
        end

        :ok

      {:error, reason} ->
        Logger.warning("Failed to rescue jobs of lost servers", reason: inspect(reason))
    end
  rescue
    error ->
      Logger.warning("Failed to rescue jobs of lost servers", reason: Exception.message(error))
  catch
    :exit, reason ->
      Logger.warning("Failed to rescue jobs of lost servers", reason: inspect(reason))
  end

  defp hand_back(%{conf: conf, producers: producers}) do
    uuids = for {uuid} <- :ets.tab2list(producers), do: uuid

    case OrphanRescue.hand_back(repo(conf), conf.prefix, {conf.node, uuids},
           timeout: @query_timeout_ms
         ) do
      [] -> :ok
      jobs -> Logger.info("Returned unfinished background jobs [#{describe(jobs)}]")
    end
  rescue
    error ->
      Logger.warning("Failed to return unfinished background jobs; another server rescues them",
        reason: Exception.message(error)
      )
  catch
    :exit, reason ->
      Logger.warning("Failed to return unfinished background jobs; another server rescues them",
        reason: inspect(reason)
      )
  end

  defp repo(conf), do: if(Process.whereis(ControlRepo), do: ControlRepo, else: conf.repo)

  defp describe(jobs), do: Enum.map_join(jobs, ", ", &"#{&1.worker}##{&1.id}")
end
