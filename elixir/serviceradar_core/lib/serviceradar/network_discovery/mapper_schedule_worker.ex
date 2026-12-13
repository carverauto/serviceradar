defmodule ServiceRadar.NetworkDiscovery.MapperScheduleWorker do
  @moduledoc """
  Core owns the timer only while a mapper job uses a query. A unique Oban
  job sleeps between executions. The minute reconciliation tick recovers
  missing timers and picks up interval changes without duplicating a timer.
  Neither the query nor its results are stored in Oban. Runs keep to the slots
  counted from the timer's creation. A slot that passes during a run is skipped.
  """

  use Oban.Worker,
    queue: :monitoring,
    max_attempts: 1,
    unique: [period: :infinity, states: :incomplete, keys: [:job_id, :interval]]

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Ash.Page
  alias ServiceRadar.NetworkDiscovery.MapperJob
  alias ServiceRadar.NetworkDiscovery.MapperRun
  alias ServiceRadar.NetworkDiscovery.MapperTargets
  alias ServiceRadar.SweepJobs.ObanSupport

  require Ash.Query
  require Logger

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"job_id" => id, "interval" => interval}} = timer) do
    actor = SystemActor.system(:mapper_schedule)

    case Ash.get(MapperJob, id, actor: actor, not_found_error?: false) do
      {:ok, %{enabled: true, interval: ^interval} = job} -> execute(job, timer, actor)
      {:ok, _obsolete} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  def perform(%Oban.Job{args: args}) when not is_map_key(args, "job_id") do
    actor = SystemActor.system(:mapper_schedule)

    errors =
      MapperJob
      |> Ash.Query.filter(enabled == true)
      |> Ash.Query.select([:id, :interval, :options])
      |> Page.stream!(actor: actor)
      |> Stream.filter(&MapperTargets.dynamic?/1)
      |> Enum.count(fn job ->
        case ensure_scheduled(job) do
          {:ok, _} ->
            false

          {:error, _} ->
            Logger.warning("Could not enqueue discovery schedule for #{job.id}")
            true
        end
      end)

    if errors == 0, do: :ok, else: {:error, {:schedule_failures, errors}}
  end

  defp ensure_scheduled(job) do
    %{job_id: job.id, interval: job.interval}
    |> new()
    |> ObanSupport.safe_insert()
  end

  defp execute(job, timer, actor) do
    with true <- MapperTargets.dynamic?(job),
         {:ok, seconds} <- MapperTargets.interval_seconds(job.interval) do
      case MapperRun.dispatch(job, actor: actor, source: :automation, trigger_source: "schedule") do
        {:ok, _command_id} -> :ok
        {:error, reason} -> record_error(job, actor, MapperRun.message(reason))
      end

      {:snooze, until_next_slot(timer, seconds)}
    else
      false -> :ok
      _ -> record_error(job, actor, "Set a valid discovery interval and save the job.")
    end
  end

  # The timer never fires before its slot, but this node's clock can be behind.
  defp until_next_slot(timer, seconds) do
    now = DateTime.utc_now()
    reached = Enum.max([now, timer.scheduled_at], DateTime)
    elapsed = DateTime.diff(reached, timer.inserted_at, :millisecond)
    interval = seconds * 1_000
    next = DateTime.add(reached, interval - Integer.mod(elapsed, interval), :millisecond)
    ceil(DateTime.diff(next, now, :millisecond) / 1_000)
  end

  # No run started, so last_run_at stays put. Sweep promotion measures its
  # cooldown from that time.
  defp record_error(job, actor, message) do
    attrs = %{
      last_run_status: :error,
      last_run_error: message,
      last_run_interface_count: nil
    }

    case Ash.update(job, attrs, action: :record_run, actor: actor) do
      {:ok, _} -> :ok
      {:error, _} -> Logger.warning("Could not record discovery dispatch failure for #{job.id}")
    end
  end
end
