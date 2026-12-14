defmodule ServiceRadar.Jobs.JobHealthMonitor do
  @moduledoc """
  Watches the background jobs of this installation from outside the job queues.

  Every application that runs Oban starts it. It collects from Oban's telemetry
  which jobs completed and which were interrupted, and hands that to
  `ServiceRadar.Jobs.JobHealth` every half minute. Every minute it

    * reports recurring jobs that stopped completing or keep being interrupted,
      including the schedules of `ng_job_schedules`
      (`ServiceRadar.Jobs.ScheduleHealthCheck`);
    * repairs pending recurring jobs that would never run
      (`ServiceRadar.Jobs.CronBacklogRepair`).

  It is a process and not a job, because a job that checks whether the queues move
  waits in one of them.
  """

  use GenServer

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Jobs.CronBacklogRepair
  alias ServiceRadar.Jobs.JobHealth
  alias ServiceRadar.Jobs.JobSchedule
  alias ServiceRadar.Jobs.ScheduleHealthCheck
  alias ServiceRadar.Repo

  require Logger

  @record_interval_ms 30_000
  @check_interval_ms 60_000
  @handler_id {__MODULE__, :jobs}

  @doc "Options: `:oban`, the configuration Oban is started with."
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Records that a run of `worker` was cut short by `reason`."
  @spec interrupted(String.t(), String.t()) :: :ok
  def interrupted(worker, reason), do: GenServer.cast(__MODULE__, {:interrupted, worker, reason})

  @doc """
  Also expects the jobs of `crontab`, which Oban's configuration does not list.

  For `ServiceRadar.Jobs.CronChain`, which repeats it every minute: a schedule that
  is known already costs nothing, and one that could not be stored is tried again.
  """
  @spec expect(JobHealth.crontab()) :: :ok
  def expect(crontab), do: GenServer.cast(__MODULE__, {:expect, crontab})

  @impl GenServer
  def init(opts) do
    Process.flag(:trap_exit, true)
    crontab = opts |> Keyword.fetch!(:oban) |> crontab()
    completed = :ets.new(__MODULE__, [:set, :public, write_concurrency: true])

    :telemetry.detach(@handler_id)

    :telemetry.attach_many(
      @handler_id,
      [[:oban, :job, :stop], [:oban, :job, :exception]],
      &__MODULE__.handle_job/4,
      %{completed: completed}
    )

    Process.send_after(self(), :record, @record_interval_ms)

    {:ok, %{completed: completed, interrupted: %{}, crontab: crontab}, {:continue, :expect}}
  end

  # The database may not answer yet. Nothing can be checked before this is done.
  @impl GenServer
  def handle_continue(:expect, state), do: handle_info(:expect, state)

  @impl GenServer
  def handle_info(:expect, state) do
    case attempt("register recurring background jobs", fn -> JobHealth.expect(state.crontab) end) do
      :ok -> Process.send_after(self(), :check, @check_interval_ms)
      :error -> Process.send_after(self(), :expect, @record_interval_ms)
    end

    {:noreply, state}
  end

  def handle_info(:record, state) do
    Process.send_after(self(), :record, @record_interval_ms)
    {:noreply, record(state)}
  end

  def handle_info(:check, state) do
    Process.send_after(self(), :check, @check_interval_ms)

    attempt("check the job schedules", &check_schedules/0)

    attempt("check the health of background jobs", fn ->
      JobHealth.evaluate(Map.keys(state.crontab))
    end)

    attempt("repair pending background jobs", &CronBacklogRepair.run/0)

    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl GenServer
  def handle_cast({:interrupted, worker, reason}, state) do
    interrupted =
      Map.update(state.interrupted, worker, {1, reason}, fn {count, _} -> {count + 1, reason} end)

    {:noreply, %{state | interrupted: interrupted}}
  end

  def handle_cast({:expect, crontab}, state) do
    new = Map.reject(crontab, fn {worker, cron} -> state.crontab[worker] == cron end)

    with false <- new == %{},
         :ok <-
           attempt("register recurring background jobs", fn -> JobHealth.also_expect(new) end) do
      {:noreply, %{state | crontab: Map.merge(state.crontab, new)}}
    else
      _known_or_failed -> {:noreply, state}
    end
  end

  @impl GenServer
  def terminate(_reason, state) do
    :telemetry.detach(@handler_id)
    record(state)
  end

  @doc false
  # Runs in the job process, or in the producer for a job that was killed.
  #
  # A job that snoozes did its work for now. A worker that also runs on demand
  # reschedules itself that way and would otherwise never count as completed.
  def handle_job([:oban, :job, :stop], _measurements, %{state: state, job: job}, config)
      when state in [:success, :snoozed] do
    cron =
      case job.meta do
        %{"cron_expr" => expression, "cron_tz" => timezone} -> {expression, timezone}
        _on_demand -> nil
      end

    remember(config.completed, {job.worker, cron})
  end

  def handle_job([:oban, :job, :exception], _measurements, metadata, _config) do
    case metadata do
      %{reason: %Oban.TimeoutError{} = reason, job: job} ->
        interrupted(job.worker, Exception.message(reason))

      %{kind: :exit, reason: :killed, job: job} ->
        interrupted(job.worker, "its process was killed")

      _failed ->
        :ok
    end
  end

  def handle_job(_event, _measurements, _metadata, _config), do: :ok

  @doc false
  # Worker name => {expression, timezone} of the jobs this instance inserts. Only a
  # leader does, so an instance that never leads has none, whatever its crontab says.
  def crontab(oban) do
    case Oban.Config.new(oban) do
      %{peer: {Oban.Peers.Isolated, [leader?: false]}} ->
        %{}

      conf ->
        for {Oban.Cron, opts} <- conf.plugins,
            entry <- Keyword.get(opts, :crontab, []),
            into: %{} do
          cron = {elem(entry, 0), Keyword.get(opts, :timezone, "Etc/UTC")}
          {Oban.Worker.to_string(elem(entry, 1)), cron}
        end
    end
  end

  # What cannot be written now is written with the next round.
  defp record(state) do
    completed =
      for [worker] <- :ets.match(state.completed, {:"$1", :_}), into: %{} do
        [{worker, cron}] = :ets.take(state.completed, worker)
        {worker, cron || state.crontab[worker]}
      end

    if attempt("record completed jobs", fn -> record_completed(completed) end) == :error do
      Enum.each(completed, &remember(state.completed, &1))
    end

    case attempt("record interrupted jobs", fn -> record_interrupted(state.interrupted) end) do
      :ok -> %{state | interrupted: %{}}
      :error -> state
    end
  end

  defp remember(table, {_worker, nil} = entry), do: :ets.insert_new(table, entry)
  defp remember(table, entry), do: :ets.insert(table, entry)

  defp record_completed(completed) when completed == %{}, do: :ok
  defp record_completed(completed), do: JobHealth.completed(completed)

  defp record_interrupted(interrupted) when interrupted == %{}, do: :ok

  defp record_interrupted(interrupted) do
    {:ok, :ok} =
      Repo.transaction(fn ->
        for {worker, {count, reason}} <- Enum.sort(interrupted) do
          JobHealth.interrupted(worker, count, reason)
        end

        :ok
      end)
  end

  defp check_schedules do
    {:ok, schedules} =
      JobSchedule.list_enabled(actor: SystemActor.system(:background_job_health))

    schedules |> ScheduleHealthCheck.stale_schedules() |> JobHealth.stale_schedules()
  end

  # A failure is logged and tried again with the next round. It must not stop this
  # process, whose supervisor also carries the rest of the application.
  defp attempt(what, fun) do
    fun.()
    :ok
  rescue
    error ->
      Logger.warning("Failed to #{what}", reason: Exception.message(error))
      :error
  catch
    :exit, reason ->
      Logger.warning("Failed to #{what}", reason: inspect(reason))
      :error
  end
end
