defmodule ServiceRadar.Jobs.JobHealth do
  @moduledoc """
  Remembers when each recurring background job last completed, and reports the
  ones that stopped completing or keep being interrupted.

  ## What is expected of a job

  Nothing has to be registered by hand:

    * a job of the Oban crontab (AshOban schedulers included) or
      `ServiceRadar.Jobs.CronChain` is expected from its cron expression;
    * a job that schedules its own next run is expected from that next run, which
      `ServiceRadar.Jobs.SelfScheduling` marks with the interval. When a run
      completes without a next one, the chain was ended on purpose and nothing is
      expected any more.

  A job is overdue when three runs in a row should have completed, plus its time
  limit (`ServiceRadar.Jobs.TimeLimit`). It does not matter why: it may wait
  behind another job, fail every time, or not be enqueued at all.

  A job is interrupted when it is stopped at its time limit, or when the server
  that runs it disappears. Three times within six hours is reported.

  ## Reports

  An episode is one OCSF event and one alert when it starts, and one event and
  the resolved alert when it ends. The row holds the key of its alert, so each
  episode is reported once, whichever server notices it. When many jobs have the
  same problem at once, such as a queue that stands still, they share one alert.
  """

  use Ecto.Schema

  import Ecto.Query, only: [from: 2]

  alias Oban.Cron.Expression
  alias Oban.Job
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Events.OcsfEventPublisher
  alias ServiceRadar.EventWriter.OCSF
  alias ServiceRadar.Jobs.SelfScheduling
  alias ServiceRadar.Jobs.TimeLimit
  alias ServiceRadar.Monitoring.Alert
  alias ServiceRadar.Repo
  alias ServiceRadar.SweepJobs.ObanSupport

  require Ash.Query
  require Logger

  @missed_runs 3
  @interruptions 3
  @interruption_window_seconds 6 * 3_600
  # More new episodes than this at once have one cause and get one alert.
  @separate_alerts 3
  # Rows as old as an outage look overdue until the jobs had a chance to run.
  @restart_grace_seconds 3_600

  @schema_prefix "platform"
  @primary_key {:name, :string, autogenerate: false}
  schema "background_job_health" do
    field :schedule, :string
    field :interval_seconds, :integer
    field :last_completed_at, :utc_datetime_usec
    field :overdue_at, :utc_datetime_usec
    field :overdue_alert, :string
    field :interruptions, :integer, default: 0
    field :last_interrupted_at, :utc_datetime_usec
    field :last_interruption, :string
    field :interrupted_alert, :string
  end

  @type t :: %__MODULE__{}
  @type cron :: {expression :: String.t(), timezone :: String.t()}
  @type crontab :: %{optional(String.t()) => cron()}

  @doc """
  Expects the jobs of `crontab`, which maps worker names to their schedule.

  Called when a server starts. Jobs that are already known get the time of one
  run before they can become overdue, because they may not have run during an
  outage. A server without a crontab inserts no recurring jobs, so its start
  changes nothing.
  """
  @spec expect(crontab(), DateTime.t()) :: :ok
  def expect(crontab, now \\ DateTime.utc_now())

  def expect(crontab, _now) when crontab == %{}, do: :ok

  def expect(crontab, now) do
    register(crontab, now)
    postpone(__MODULE__, now)
  end

  @doc """
  Like `expect/2`, for jobs that a running server adds later. Only the jobs of
  `crontab` get the time of one run; the others keep theirs.
  """
  @spec also_expect(crontab(), DateTime.t()) :: :ok
  def also_expect(crontab, now \\ DateTime.utc_now()) do
    register(crontab, now)
    postpone(from(h in __MODULE__, where: h.name in ^Map.keys(crontab)), now)
  end

  defp register(crontab, now) do
    rows =
      for {name, cron} <- Enum.sort(crontab), expectation = from_cron(name, cron, now) do
        Map.put(expectation, :name, name)
      end

    Repo.insert_all(__MODULE__, rows, on_conflict: :nothing)
  end

  defp postpone(jobs, now) do
    grace =
      from(h in jobs,
        where: not is_nil(h.overdue_at) and is_nil(h.overdue_alert),
        update: [
          set: [
            overdue_at:
              fragment(
                "GREATEST(?, ?::timestamp + make_interval(secs => LEAST(?, ?) + ?))",
                h.overdue_at,
                ^DateTime.to_naive(now),
                h.interval_seconds,
                ^@restart_grace_seconds,
                ^div(TimeLimit.default(), 1_000)
              )
          ]
        ]
      )

    Repo.update_all(grace, [])
    :ok
  end

  @doc """
  Records that jobs completed. `completed` maps worker names to the schedule of
  the cron tick that completed, or to `nil`.
  """
  @spec completed(%{optional(String.t()) => cron() | nil}, DateTime.t()) :: :ok
  def completed(completed, now \\ DateTime.utc_now()) do
    {:ok, :ok} =
      Repo.transaction(fn ->
        successors = completed |> Map.keys() |> successors()

        {expected, others} =
          completed
          |> Enum.sort()
          |> Enum.map(fn {name, cron} ->
            {name, from_cron(name, cron, now) || from_successor(name, successors[name])}
          end)
          |> Enum.split_with(fn {_name, expectation} -> expectation end)

        rows =
          for {name, expectation} <- expected do
            Map.merge(expectation, %{name: name, last_completed_at: now})
          end

        Repo.insert_all(__MODULE__, rows,
          on_conflict:
            {:replace, [:schedule, :interval_seconds, :last_completed_at, :overdue_at]},
          conflict_target: :name
        )

        end_chains(Enum.map(others, &elem(&1, 0)), now)

        :overdue
        |> open_episodes(from(h in __MODULE__, where: h.name in ^Map.keys(completed)))
        |> Enum.filter(&(&1.overdue_at == nil or DateTime.after?(&1.overdue_at, now)))
        |> close(:overdue)
      end)

    :ok
  end

  @doc "Records that a run of `name` was interrupted `count` times, the last time by `reason`."
  @spec interrupted(String.t(), pos_integer(), String.t(), DateTime.t()) :: :ok
  def interrupted(name, count, reason, now \\ DateTime.utc_now()) do
    Repo.insert_all(
      __MODULE__,
      [%{name: name, interruptions: count, last_interrupted_at: now, last_interruption: reason}],
      conflict_target: :name,
      on_conflict:
        from(h in __MODULE__,
          update: [
            set: [
              interruptions:
                fragment(
                  "CASE WHEN ? > ? THEN ? ELSE 0 END + EXCLUDED.interruptions",
                  h.last_interrupted_at,
                  ^DateTime.to_naive(window_start(now)),
                  h.interruptions
                ),
              last_interrupted_at: fragment("EXCLUDED.last_interrupted_at"),
              last_interruption: fragment("EXCLUDED.last_interruption")
            ]
          ]
        )
    )

    :ok
  end

  @doc """
  Records which schedules of `ng_job_schedules` are stale, as found by
  `ServiceRadar.Jobs.ScheduleHealthCheck`.

  A schedule is reported when it stays stale for another run, because all of them
  are after an outage.
  """
  @spec stale_schedules([map()], DateTime.t()) :: :ok
  def stale_schedules(stale, now \\ DateTime.utc_now()) do
    rows =
      for entry <- stale do
        %{
          name: "job schedule #{entry.job_key}",
          schedule: "job_schedule",
          interval_seconds: entry.interval_seconds,
          last_completed_at: entry.last_enqueued_at,
          overdue_at: restart_grace(now, entry.interval_seconds)
        }
      end

    names = Enum.map(rows, & &1.name)

    {:ok, :ok} =
      Repo.transaction(fn ->
        Repo.insert_all(__MODULE__, rows,
          on_conflict:
            from(h in __MODULE__,
              update: [
                set: [
                  last_completed_at: fragment("EXCLUDED.last_completed_at"),
                  overdue_at: coalesce(h.overdue_at, fragment("EXCLUDED.overdue_at"))
                ]
              ]
            ),
          conflict_target: :name
        )

        fresh =
          from(h in __MODULE__, where: h.schedule == "job_schedule" and h.name not in ^names)

        close(open_episodes(:overdue, fresh), :overdue)
        Repo.update_all(fresh, set: [overdue_at: nil])
        :ok
      end)

    :ok
  end

  @doc """
  Reports new episodes and ends those that are over.

  `cron_workers` are the cron workers scheduled by this server, from Oban's
  crontab or `ServiceRadar.Jobs.CronChain`. A cron job is reported only by a
  server that schedules it, so a job that a release removed from its schedule
  is not reported as missing.
  """
  @spec evaluate([String.t()], DateTime.t()) :: :ok
  def evaluate(cron_workers, now \\ DateTime.utc_now()) do
    overdue =
      from(h in __MODULE__,
        where: is_nil(h.overdue_alert) and h.overdue_at <= ^now,
        where:
          h.schedule == "job_schedule" or
            (h.schedule == "cron" and h.name in ^cron_workers) or
            (h.schedule == "self" and h.name in subquery(incomplete_workers()))
      )

    interrupted =
      from(h in __MODULE__,
        where: is_nil(h.interrupted_alert) and h.interruptions >= ^@interruptions,
        where: h.last_interrupted_at > ^window_start(now)
      )

    quiet = from(h in __MODULE__, where: h.last_interrupted_at <= ^window_start(now))

    {:ok, :ok} = Repo.transaction(fn -> open(overdue, :overdue) end)
    {:ok, :ok} = Repo.transaction(fn -> open(interrupted, :interrupted) end)

    {:ok, :ok} =
      Repo.transaction(fn -> close(open_episodes(:interrupted, quiet), :interrupted) end)

    :ok
  end

  # -- What is expected ---------------------------------------------------------

  defp from_cron(_name, nil, _now), do: nil

  defp from_cron(name, {expression, timezone}, now) do
    with {:ok, cron} <- Expression.parse(expression),
         {:ok, now} <- DateTime.shift_zone(now, timezone),
         [%DateTime{} = first, %DateTime{} = second | _] = runs <- runs(cron, now),
         %DateTime{} = last <- List.last(runs) do
      %{
        schedule: "cron",
        interval_seconds: DateTime.diff(second, first),
        overdue_at: last |> DateTime.shift_zone!("Etc/UTC") |> allow_run(name)
      }
    else
      # `@reboot` has no next run.
      _not_recurring -> nil
    end
  end

  defp restart_grace(now, interval) do
    DateTime.add(
      now,
      min(interval, @restart_grace_seconds) * 1_000 + TimeLimit.default(),
      :millisecond
    )
  end

  defp runs(cron, now) do
    now
    |> Stream.iterate(fn
      %DateTime{} = run -> Expression.next_at(cron, run)
      unknown -> unknown
    end)
    |> Enum.slice(1, @missed_runs)
  end

  defp from_successor(_name, nil), do: nil

  defp from_successor(name, %{scheduled_at: scheduled_at, interval: interval}) do
    %{
      schedule: "self",
      interval_seconds: interval,
      overdue_at:
        scheduled_at |> DateTime.shift(second: (@missed_runs - 1) * interval) |> allow_run(name)
    }
  end

  defp allow_run(%DateTime{} = due, name) do
    due
    |> DateTime.add(TimeLimit.limit(%Job{worker: name, args: %{}}), :millisecond)
    |> Map.update!(:microsecond, fn {microsecond, _precision} -> {microsecond, 6} end)
  end

  defp successors(names) do
    interval = SelfScheduling.interval_key()

    from(j in incomplete_jobs(),
      where: j.worker in ^names and fragment("jsonb_exists(?, ?)", j.meta, ^interval),
      group_by: j.worker,
      select: {
        j.worker,
        %{
          scheduled_at: max(j.scheduled_at),
          interval: max(fragment("(? ->> ?)::int", j.meta, ^interval))
        }
      }
    )
    |> Repo.all(prefix: ObanSupport.prefix())
    |> Map.new()
  end

  defp incomplete_workers do
    from(j in incomplete_jobs(),
      prefix: ^ObanSupport.prefix(),
      select: j.worker
    )
  end

  defp incomplete_jobs do
    from(j in Job, where: j.state in ["available", "scheduled", "executing", "retryable"])
  end

  defp end_chains(names, now) do
    Repo.update_all(
      from(h in __MODULE__, where: h.name in ^names and h.schedule == "self"),
      set: [overdue_at: nil, last_completed_at: now]
    )
  end

  defp window_start(now), do: DateTime.shift(now, second: -@interruption_window_seconds)

  # -- Episodes -----------------------------------------------------------------

  defp open_episodes(:overdue, query) do
    Repo.all(
      from(h in query, where: not is_nil(h.overdue_alert), order_by: h.name, lock: "FOR UPDATE")
    )
  end

  defp open_episodes(:interrupted, query) do
    Repo.all(
      from(h in query,
        where: not is_nil(h.interrupted_alert),
        order_by: h.name,
        lock: "FOR UPDATE"
      )
    )
  end

  defp open(query, kind) do
    case Repo.all(from(h in query, order_by: h.name, lock: "FOR UPDATE SKIP LOCKED")) do
      [] ->
        :ok

      jobs ->
        shared = "background_jobs:#{kind}"
        shared? = length(jobs) > @separate_alerts or with_alert(kind, shared) != []

        jobs
        |> Enum.group_by(&if(shared?, do: shared, else: "#{shared}:#{&1.name}"))
        |> Enum.each(fn {key, jobs} -> report_start(kind, key, jobs) end)
    end
  end

  defp report_start(kind, key, jobs) do
    set_alert(kind, jobs, key)
    [event | _] = for job <- jobs, do: publish(kind, :start, job)

    title =
      case jobs do
        [job] -> "#{subject(job)} #{problem(kind)}"
        jobs -> "#{length(jobs)} background jobs: #{problem(kind)}"
      end

    metadata = %{"background_jobs" => kind |> with_alert(key) |> Enum.map(& &1.name)}

    case active_alerts(key) do
      [] ->
        Ash.create!(
          Alert,
          %{
            title: title,
            description: Enum.map_join(jobs, "\n", &message(kind, :start, &1)),
            severity: :warning,
            source_type: :system,
            source_id: key,
            event_id: event.id,
            event_time: event.time,
            metadata: metadata,
            tags: ["background_jobs", to_string(kind)]
          },
          action: :trigger,
          actor: actor()
        )

      alerts ->
        Enum.each(
          alerts,
          &Ash.update!(&1, %{metadata: metadata}, action: :update_metadata, actor: actor())
        )
    end

    :ok
  end

  defp close(jobs, kind) do
    set_alert(kind, jobs, nil)
    Enum.each(jobs, &publish(kind, :end, &1))

    for key <- jobs |> Enum.map(&Map.fetch!(&1, alert_field(kind))) |> Enum.uniq(),
        with_alert(kind, key) == [],
        alert <- active_alerts(key) do
      Ash.update!(
        alert,
        %{resolved_by: "background_job_health", resolution_note: "The background jobs recovered"},
        action: :resolve,
        actor: actor()
      )
    end

    :ok
  end

  defp set_alert(kind, jobs, key) do
    names = Enum.map(jobs, & &1.name)

    Repo.update_all(from(h in __MODULE__, where: h.name in ^names),
      set: [{alert_field(kind), key}]
    )
  end

  defp with_alert(kind, key) do
    Repo.all(from(h in __MODULE__, where: field(h, ^alert_field(kind)) == ^key, order_by: h.name))
  end

  defp alert_field(:overdue), do: :overdue_alert
  defp alert_field(:interrupted), do: :interrupted_alert

  defp active_alerts(key) do
    Alert
    |> Ash.Query.for_read(:active, %{}, actor: actor())
    |> Ash.Query.filter(source_type == :system and source_id == ^key)
    |> Ash.read!(actor: actor())
    |> case do
      %{results: alerts} -> alerts
      alerts -> alerts
    end
  end

  defp actor, do: SystemActor.system(:background_job_health)

  # -- Wording ------------------------------------------------------------------

  defp subject(job), do: "Background job #{job.name |> String.split(".") |> List.last()}"

  defp problem(:overdue), do: "no longer completes"
  defp problem(:interrupted), do: "is interrupted repeatedly"

  defp message(:overdue, :start, job) do
    did = if job.schedule == "job_schedule", do: "was enqueued", else: "completed"

    last =
      case job.last_completed_at do
        nil -> "No run is known."
        at -> "It last #{did} at #{at |> DateTime.truncate(:second) |> DateTime.to_iso8601()}."
      end

    "#{job.name} should run every #{job.interval_seconds} seconds. #{last}"
  end

  defp message(:interrupted, :start, job) do
    "#{job.name} was interrupted #{job.interruptions} times: #{job.last_interruption}."
  end

  defp message(:overdue, :end, job), do: "#{job.name} completes again."
  defp message(:interrupted, :end, job), do: "#{job.name} is no longer interrupted."

  defp publish(kind, phase, job) do
    activity_id = OCSF.activity_log_update()

    severity_id =
      if phase == :start, do: OCSF.severity_high(), else: OCSF.severity_informational()

    status_id = if phase == :start, do: OCSF.status_failure(), else: OCSF.status_success()
    message = message(kind, phase, job)
    time = DateTime.utc_now()

    event = %{
      id: OcsfEventPublisher.generate_id(time),
      time: time,
      class_uid: OCSF.class_event_log_activity(),
      category_uid: OCSF.category_system_activity(),
      type_uid: OCSF.type_uid(OCSF.class_event_log_activity(), activity_id),
      activity_id: activity_id,
      activity_name: OCSF.log_activity_name(activity_id),
      severity_id: severity_id,
      severity: OCSF.severity_name(severity_id),
      status_id: status_id,
      status: OCSF.status_name(status_id),
      status_code: "background_job_#{kind}_#{phase}",
      message: message,
      metadata:
        [product_name: "Oban", correlation_uid: job.name]
        |> OCSF.build_metadata()
        |> Map.put(:event_family, "background_job_health"),
      observables: [%{"name" => "Oban Worker", "type" => "string", "value" => job.name}],
      actor: OCSF.build_actor(app_name: "serviceradar_core", process: job.name),
      log_name: "serviceradar.oban",
      log_provider: "serviceradar_core",
      log_level: if(phase == :start, do: "error", else: "info"),
      raw_data:
        Jason.encode!(%{
          "job" => job.name,
          "schedule" => job.schedule,
          "interval_seconds" => job.interval_seconds,
          "last_completed_at" => job.last_completed_at,
          "interruptions" => job.interruptions,
          "last_interruption" => job.last_interruption
        })
    }

    with {:error, reason} <- OcsfEventPublisher.publish(event, family: :jobs) do
      Logger.warning("Failed to publish a background job health event",
        worker: job.name,
        reason: inspect(reason)
      )
    end

    event
  end
end
