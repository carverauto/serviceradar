defmodule ServiceRadarWebNG.Dashboards.ReportScannerWorker do
  @moduledoc """
  Periodic scanner for due authored dashboard email reports.

  This is intentionally one job for all dashboard schedules. Each due schedule
  produces an idempotent delivery row and one delivery worker job. It runs by
  `SERVICERADAR_DASHBOARD_REPORT_SCANNER_CRON`, see `ServiceRadar.Jobs.CronChain`.

  A due time that passed while no scan ran is delivered once, however many later
  ones passed with it. After more than six hours it is not delivered any more: the
  schedule continues with its next regular time.
  """

  use Oban.Worker,
    queue: :web_maintenance,
    max_attempts: 3,
    unique: [period: 55, states: :incomplete]

  alias Oban.Cron.Expression
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Dashboards.DashboardReportDelivery
  alias ServiceRadar.Dashboards.DashboardReportSchedule
  alias ServiceRadar.Jobs.CronChain
  alias ServiceRadar.Repo
  alias ServiceRadar.SweepJobs.ObanSupport
  alias ServiceRadarWebNG.Dashboards.Authored
  alias ServiceRadarWebNG.Dashboards.ReportDeliveryWorker

  require Logger

  @default_limit 100
  @default_cron "* * * * *"
  # A report is still worth sending this long after its due time.
  @late_seconds 6 * 3_600

  @doc "The cron expression this job runs by, or `nil` while it is disabled."
  @spec schedule() :: String.t() | nil
  def schedule, do: if(config(:enabled?, false), do: config(:scanner_cron, @default_cron))

  @doc "Inserts the next scheduled run unless one is pending. Does nothing while disabled."
  @spec ensure_scheduled() ::
          {:ok, Oban.Job.t() | :already_scheduled | :disabled} | {:error, term()}
  def ensure_scheduled, do: CronChain.ensure_scheduled(__MODULE__, schedule())

  @impl Oban.Worker
  def perform(%Oban.Job{args: args} = job) do
    CronChain.run(job, schedule(), fn -> run(args) end)
  end

  defp run(args) do
    if enabled?(args) do
      scan_due_schedules(limit_arg(args))
    else
      Logger.debug("Dashboard report scanner skipped because scheduled reports are disabled")
      :ok
    end
  end

  @doc "Enqueue a manual scan, also while scheduled reports are disabled."
  @spec enqueue_manual(keyword()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue_manual(opts \\ []) do
    args = maybe_put(%{"enabled" => true, "manual" => true}, "limit", Keyword.get(opts, :limit))

    args
    |> new()
    |> ObanSupport.safe_insert()
  end

  defp scan_due_schedules(limit) do
    actor = system_actor()
    now = DateTime.utc_now()

    case due_schedules(actor, limit) do
      {:ok, schedules} ->
        summary =
          Enum.reduce(schedules, %{queued: 0, skipped: 0, failed: 0}, fn schedule, acc ->
            case handle_due(actor, schedule, now) do
              {:ok, outcome} -> Map.update!(acc, outcome, &(&1 + 1))
              {:error, reason} -> record_scan_failure(actor, schedule, reason, acc)
            end
          end)

        Logger.info(
          "Dashboard report scanner completed: queued=#{summary.queued} " <>
            "skipped=#{summary.skipped} failed=#{summary.failed}"
        )

        :ok

      {:error, reason} ->
        Logger.warning("Dashboard report scanner failed", reason: inspect(reason))
        {:error, reason}
    end
  end

  defp due_schedules(actor, limit) do
    DashboardReportSchedule
    |> Ash.Query.for_read(:due)
    |> Ash.Query.sort(next_due_at: :asc)
    |> Ash.Query.limit(limit)
    |> Ash.read(actor: actor)
  end

  defp handle_due(actor, schedule, now) do
    due_at = schedule.next_due_at
    # Counted from now and not from the old due time: otherwise every due time that
    # passed while no scan ran would send its own report.
    next_due_at = next_due_at(schedule, Enum.max([due_at, now], DateTime))

    if DateTime.before?(due_at, oldest_due_at(now)) do
      skip_missed(actor, schedule, due_at, next_due_at)
    else
      enqueue_delivery(actor, schedule, due_at, next_due_at)
    end
  end

  # What the previous scan could not see yet is not late, however seldom scans run.
  defp oldest_due_at(now) do
    previous_scan = (schedule() || @default_cron) |> Expression.parse!() |> Expression.last_at(now)
    DateTime.shift(previous_scan, second: -@late_seconds)
  end

  defp skip_missed(actor, schedule, due_at, next_due_at) do
    with {:ok, _schedule} <-
           schedule
           |> Ash.Changeset.for_update(:skip_missed, %{due_at: due_at, next_due_at: next_due_at}, actor: actor)
           |> Ash.update(actor: actor) do
      Logger.warning(
        "Dashboard report schedule #{schedule.id} was due at #{due_at}, too long ago to deliver; " <>
          "its next report is due at #{next_due_at}"
      )

      {:ok, :skipped}
    end
  end

  defp enqueue_delivery(actor, schedule, due_at, next_due_at) do
    case Repo.transaction(fn ->
           with {:ok, delivery, delivery_notifications} <- create_delivery(actor, schedule, due_at),
                {:ok, _schedule, schedule_notifications} <- record_due_enqueue(actor, schedule, due_at, next_due_at),
                {:ok, _job} <- ensure_delivery_job(delivery) do
             delivery_notifications ++ schedule_notifications
           else
             {:error, reason} -> Repo.rollback(reason)
           end
         end) do
      {:ok, notifications} ->
        Ash.Notifier.notify(notifications)
        {:ok, :queued}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp create_delivery(actor, schedule, due_at) do
    attrs = %{
      schedule_id: schedule.id,
      dashboard_id: schedule.dashboard_id,
      due_at: due_at,
      status: :pending,
      recipients: schedule.recipients || [],
      recipient_count: length(schedule.recipients || []),
      rendered_metadata: %{}
    }

    DashboardReportDelivery
    |> Ash.Changeset.for_create(:create, attrs, actor: actor)
    |> Ash.create(actor: actor, return_notifications?: true)
  end

  defp record_due_enqueue(actor, schedule, due_at, next_due_at) do
    schedule
    |> Ash.Changeset.for_update(
      :record_due_enqueue,
      %{due_at: due_at, next_due_at: next_due_at},
      actor: actor
    )
    |> Ash.update(actor: actor, return_notifications?: true)
  end

  defp ensure_delivery_job(%{status: status}) when status in [:sent, "sent"] do
    {:ok, :already_sent}
  end

  defp ensure_delivery_job(delivery) do
    %{"delivery_id" => delivery.id}
    |> ReportDeliveryWorker.new()
    |> ObanSupport.safe_insert()
  end

  defp record_scan_failure(actor, schedule, reason, acc) do
    _ =
      schedule
      |> Ash.Changeset.for_update(:record_failure, %{last_error: inspect(reason)}, actor: actor)
      |> Ash.update(actor: actor)

    Logger.warning("Dashboard report schedule enqueue failed",
      schedule_id: schedule.id,
      reason: inspect(reason)
    )

    %{acc | failed: acc.failed + 1}
  end

  defp next_due_at(schedule, after_time) do
    Authored.next_due_at(schedule.cron, schedule.timezone || "UTC", after_time)
  end

  defp system_actor, do: SystemActor.system(:dashboard_report_scanner)

  defp enabled?(args), do: bool_arg(args, "enabled", config(:enabled?, true))

  defp limit_arg(args) do
    args
    |> Map.get("limit")
    |> positive_integer(config(:scanner_limit, @default_limit))
  end

  defp config(key, default) do
    :serviceradar_web_ng
    |> Application.get_env(:dashboard_reports, [])
    |> Keyword.get(key, default)
  end

  defp bool_arg(args, key, default) do
    case Map.get(args || %{}, key) do
      value when value in [true, "true", "1", 1, "yes"] -> true
      value when value in [false, "false", "0", 0, "no"] -> false
      _ -> default
    end
  end

  defp positive_integer(value, _default) when is_integer(value) and value > 0, do: value

  defp positive_integer(value, default) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {int, ""} when int > 0 -> int
      _ -> default
    end
  end

  defp positive_integer(_value, default), do: default

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
