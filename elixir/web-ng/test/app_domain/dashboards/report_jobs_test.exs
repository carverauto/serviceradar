defmodule ServiceRadarWebNG.Dashboards.ReportJobsTest do
  use ServiceRadarWebNG.DataCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import Swoosh.TestAssertions

  alias ServiceRadar.Dashboards.DashboardReportDelivery
  alias ServiceRadar.Dashboards.DashboardReportSchedule
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Dashboards
  alias ServiceRadarWebNG.Dashboards.ReportDeliveryWorker
  alias ServiceRadarWebNG.Dashboards.ReportScannerWorker
  alias ServiceRadarWebNG.Jobs.CronScheduler
  alias ServiceRadarWebNG.Jobs.JobCatalog

  require Ash.Query

  defmodule ReportSRQLStub do
    @moduledoc false

    def query("services" <> _rest, _opts) do
      {:ok,
       %{
         "results" => [
           %{
             "service" => "core",
             "status" => "ok",
             "value" => 1,
             "observed_at" => ~U[2026-08-30 18:00:00Z]
           },
           %{
             "service" => "web-ng",
             "status" => "ok",
             "value" => 1,
             "observed_at" => ~U[2026-08-30 18:01:00Z]
           }
         ]
       }}
    end

    def query(_query, _opts), do: {:ok, %{"results" => []}}
  end

  setup do
    old_srql_module = Application.get_env(:serviceradar_web_ng, :srql_module)
    Application.put_env(:serviceradar_web_ng, :srql_module, ReportSRQLStub)

    on_exit(fn ->
      if old_srql_module do
        Application.put_env(:serviceradar_web_ng, :srql_module, old_srql_module)
      else
        Application.delete_env(:serviceradar_web_ng, :srql_module)
      end
    end)

    ensure_oban_started!()

    user = admin_user_fixture()

    user =
      Ash.update!(user, %{timezone: "America/Chicago"},
        action: :update_timezone_preference,
        actor: user
      )

    scope = Scope.for_user(user)

    {:ok, dashboard} =
      Dashboards.create_authored_dashboard(scope, %{
        title: "Report Jobs #{System.unique_integer([:positive])}",
        status: :active
      })

    {:ok, _panel} =
      Dashboards.create_authored_panel(scope, %{
        dashboard_id: dashboard.id,
        title: "Service health",
        srql_query: "services status",
        visual_type: :table
      })

    {:ok, scope: scope, dashboard: dashboard}
  end

  @tag :web_ng_shared_fixture_db
  test "scanner enqueues one delivery for each due enabled schedule", %{scope: scope, dashboard: dashboard} do
    due_at = DateTime.shift(DateTime.utc_now(), minute: -1)
    schedule = schedule_fixture(scope, dashboard, next_due_at: due_at)

    assert :ok = ReportScannerWorker.perform(%Oban.Job{args: %{"enabled" => true, "limit" => 10}})

    assert [delivery] = deliveries_for_schedule(schedule.id)
    assert delivery.status == :pending
    assert DateTime.compare(delivery.due_at, due_at) == :eq
    assert delivery.recipients == ["noc@example.com"]

    schedule = get_schedule!(schedule.id)
    assert schedule.last_status == :queued
    assert DateTime.compare(schedule.last_due_at, due_at) == :eq
    assert DateTime.after?(schedule.next_due_at, due_at)
  end

  @tag :web_ng_shared_fixture_db
  test "a due report is sent once with the production configuration", %{scope: scope, dashboard: dashboard} do
    daily_at_this_time = Calendar.strftime(DateTime.utc_now(), "%-M %-H * * *")
    due_at = DateTime.shift(DateTime.utc_now(), minute: -3)
    schedule = schedule_fixture(scope, dashboard, cron: daily_at_this_time, next_due_at: due_at)

    start_scheduled_jobs_of_production!()
    assert eventually(fn -> match?([_scan], pending_scans()) end), "web-ng does not schedule the report scanner"

    for _scan <- 1..2 do
      [scan] = pending_scans()

      assert %{failure: 0, discard: 0} =
               Oban.drain_queue(queue: :web_maintenance, with_scheduled: scan.scheduled_at, with_recursion: true)

      assert [next_scan] = pending_scans()
      assert DateTime.after?(next_scan.scheduled_at, scan.scheduled_at)
    end

    assert_email_sent(subject: "ServiceRadar dashboard report: #{dashboard.title}")
    refute_email_sent()
    assert [%{status: :sent}] = deliveries_for_schedule(schedule.id)
  end

  @tag :web_ng_shared_fixture_db
  test "an operator can run the scan from the jobs page while the next one is pending" do
    start_scheduled_jobs_of_production!()
    assert eventually(fn -> match?([_scan], pending_scans()) end)

    {:ok, job} = JobCatalog.get_job("self:#{inspect(ReportScannerWorker)}")
    assert job.enabled
    assert {:ok, %Oban.Job{conflict?: false}} = JobCatalog.trigger_job(job)
  end

  @tag :web_ng_shared_fixture_db
  test "one report makes up for several due times, and none for those of long ago", %{scope: scope, dashboard: dashboard} do
    late = DateTime.shift(DateTime.utc_now(), minute: -30)
    weeks_late = DateTime.shift(DateTime.utc_now(), day: -40)
    late_schedule = schedule_fixture(scope, dashboard, next_due_at: late)
    old_schedule = schedule_fixture(scope, dashboard, cron: "0 6 1 * *", next_due_at: weeks_late)

    scanned_at = DateTime.utc_now()
    assert :ok = ReportScannerWorker.perform(%Oban.Job{args: %{"enabled" => true}})

    assert [_one] = deliveries_for_schedule(late_schedule.id)
    assert DateTime.after?(get_schedule!(late_schedule.id).next_due_at, scanned_at)

    assert deliveries_for_schedule(old_schedule.id) == []
    next_due_at = get_schedule!(old_schedule.id).next_due_at
    assert DateTime.after?(next_due_at, scanned_at)
    assert {next_due_at.day, next_due_at.hour} == {1, 6}
  end

  @tag :web_ng_shared_fixture_db
  test "scanner ignores disabled due schedules", %{scope: scope, dashboard: dashboard} do
    schedule =
      schedule_fixture(scope, dashboard,
        enabled: false,
        next_due_at: DateTime.shift(DateTime.utc_now(), minute: -1)
      )

    assert :ok = ReportScannerWorker.perform(%Oban.Job{args: %{"enabled" => true, "limit" => 10}})

    assert deliveries_for_schedule(schedule.id) == []
  end

  @tag :web_ng_shared_fixture_db
  test "delivery creation is idempotent for a schedule due time", %{scope: scope, dashboard: dashboard} do
    due_at = DateTime.shift(DateTime.utc_now(), minute: -2)
    schedule = schedule_fixture(scope, dashboard, next_due_at: due_at)

    attrs = %{
      schedule_id: schedule.id,
      dashboard_id: dashboard.id,
      due_at: due_at,
      status: :pending,
      recipients: ["noc@example.com"],
      recipient_count: 1,
      rendered_metadata: %{}
    }

    assert {:ok, first} =
             DashboardReportDelivery
             |> Ash.Changeset.for_create(:create, attrs, actor: system_actor())
             |> Ash.create(actor: system_actor())

    assert {:ok, second} =
             DashboardReportDelivery
             |> Ash.Changeset.for_create(:create, Map.put(attrs, :recipient_count, 2), actor: system_actor())
             |> Ash.create(actor: system_actor())

    assert first.id == second.id
    assert [delivery] = deliveries_for_schedule(schedule.id)
    assert delivery.recipient_count == 1
  end

  @tag :web_ng_shared_fixture_db
  test "delivery worker sends email and records success", %{scope: scope, dashboard: dashboard} do
    schedule = schedule_fixture(scope, dashboard, next_due_at: DateTime.shift(DateTime.utc_now(), hour: 1))
    delivery = delivery_fixture(schedule, dashboard, recipients: ["noc@example.com"])

    assert :ok = ReportDeliveryWorker.perform(%Oban.Job{args: %{"delivery_id" => delivery.id}})

    assert_email_sent(fn email ->
      assert email.to == [{"", "noc@example.com"}]
      assert email.subject == "ServiceRadar dashboard report: #{dashboard.title}"
      assert email.text_body =~ "2026-08-30T18:00:00Z"
      assert email.html_body =~ "2026-08-30T18:00:00Z"
    end)

    delivery = get_delivery!(delivery.id)
    assert delivery.status == :sent
    assert delivery.sent_at
    assert delivery.finished_at
    assert delivery.error == nil
    assert delivery.rendered_metadata["panel_count"] == 1
    assert delivery.rendered_metadata["row_count"] == 2

    schedule = get_schedule!(schedule.id)
    assert schedule.last_status == :sent
    assert schedule.last_delivered_at
    assert schedule.last_error == nil
  end

  @tag :web_ng_shared_fixture_db
  test "delivery worker sanitizes email subject and caps rendered panels", %{scope: scope, dashboard: dashboard} do
    {:ok, dashboard} =
      Dashboards.update_authored_dashboard(scope, dashboard, %{
        title: "Report Jobs\r\nBcc: attacker@example.com"
      })

    Enum.each(1..24, fn index ->
      assert {:ok, _panel} =
               Dashboards.create_authored_panel(scope, %{
                 dashboard_id: dashboard.id,
                 title: "Extra panel #{index}",
                 srql_query: "services status",
                 visual_type: :table,
                 position: index
               })
    end)

    schedule = schedule_fixture(scope, dashboard, next_due_at: DateTime.shift(DateTime.utc_now(), hour: 1))
    delivery = delivery_fixture(schedule, dashboard, recipients: ["noc@example.com"])

    assert :ok = ReportDeliveryWorker.perform(%Oban.Job{args: %{"delivery_id" => delivery.id}})

    assert_email_sent(
      to: [{"", "noc@example.com"}],
      subject: "ServiceRadar dashboard report: Report Jobs Bcc: attacker@example.com"
    )

    delivery = get_delivery!(delivery.id)
    assert delivery.status == :sent
    assert delivery.rendered_metadata["panel_count"] == 20
    assert delivery.rendered_metadata["total_panel_count"] == 25
  end

  @tag :web_ng_shared_fixture_db
  test "delivery worker records failures on delivery errors", %{scope: scope, dashboard: dashboard} do
    schedule = schedule_fixture(scope, dashboard, next_due_at: DateTime.shift(DateTime.utc_now(), hour: 1))
    delivery = delivery_fixture(schedule, dashboard, recipients: [])

    assert {:error, :no_recipients} = ReportDeliveryWorker.perform(%Oban.Job{args: %{"delivery_id" => delivery.id}})

    delivery = get_delivery!(delivery.id)
    assert delivery.status == :failed
    assert delivery.error == ":no_recipients"
    assert delivery.finished_at

    schedule = get_schedule!(schedule.id)
    assert schedule.last_status == :failed
    assert schedule.last_error == ":no_recipients"
  end

  defp schedule_fixture(scope, dashboard, attrs) do
    defaults = %{
      dashboard_id: dashboard.id,
      name: "Daily NOC #{System.unique_integer([:positive])}",
      recipients: ["noc@example.com"],
      cron: "* * * * *",
      timezone: "UTC",
      enabled: true,
      next_due_at: DateTime.shift(DateTime.utc_now(), minute: 1)
    }

    {:ok, schedule} = Dashboards.create_authored_report_schedule(scope, Map.merge(defaults, Map.new(attrs)))
    schedule
  end

  defp delivery_fixture(schedule, dashboard, attrs) do
    recipients = Keyword.get(attrs, :recipients, ["noc@example.com"])

    attrs = %{
      schedule_id: schedule.id,
      dashboard_id: dashboard.id,
      due_at: schedule.next_due_at || DateTime.utc_now(),
      status: :pending,
      recipients: recipients,
      recipient_count: length(recipients),
      rendered_metadata: %{}
    }

    {:ok, delivery} =
      DashboardReportDelivery
      |> Ash.Changeset.for_create(:create, attrs, actor: system_actor())
      |> Ash.create(actor: system_actor())

    delivery
  end

  defp deliveries_for_schedule(schedule_id) do
    DashboardReportDelivery
    |> Ash.Query.for_read(:for_schedule, %{schedule_id: schedule_id})
    |> Ash.read!(actor: system_actor())
  end

  defp get_delivery!(delivery_id) do
    DashboardReportDelivery
    |> Ash.Query.for_read(:by_id, %{id: delivery_id})
    |> Ash.read_one!(actor: system_actor())
  end

  defp get_schedule!(schedule_id) do
    DashboardReportSchedule
    |> Ash.Query.for_read(:by_id, %{id: schedule_id})
    |> Ash.read_one!(actor: system_actor())
  end

  # What web-ng starts in production, with the configuration of its release. Only the
  # queue is run by the test, which decides what time it is.
  defp start_scheduled_jobs_of_production! do
    config = Config.Reader.read!(Path.expand("../../../config/runtime.exs", __DIR__), env: :dev, target: :host)
    reports = config[:serviceradar_web_ng][:dashboard_reports]
    previous = Application.fetch_env(:serviceradar_web_ng, :dashboard_reports)
    Application.put_env(:serviceradar_web_ng, :dashboard_reports, reports)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:serviceradar_web_ng, :dashboard_reports, value)
        :error -> Application.delete_env(:serviceradar_web_ng, :dashboard_reports)
      end
    end)

    oban = config[:serviceradar_core][Oban]
    assert oban[:queues][:web_maintenance] > 0
    start_supervised!({Oban, Keyword.merge(oban, name: __MODULE__.Oban, queues: [])})
    Enum.each(CronScheduler.children(), &start_supervised!/1)
  end

  defp pending_scans do
    worker = Oban.Worker.to_string(ReportScannerWorker)

    ServiceRadar.Repo.all(
      from(j in Oban.Job, where: j.worker == ^worker and j.state in ["available", "scheduled"]),
      prefix: "platform"
    )
  end

  defp eventually(check, attempts \\ 100) do
    cond do
      check.() ->
        true

      attempts == 0 ->
        false

      true ->
        Process.sleep(50)
        eventually(check, attempts - 1)
    end
  end

  defp ensure_oban_started! do
    if ServiceRadar.SweepJobs.ObanSupport.available?() do
      :ok
    else
      oban_config = Application.fetch_env!(:serviceradar_core, Oban)
      start_supervised!({Oban, oban_config})
      :ok
    end
  end
end
