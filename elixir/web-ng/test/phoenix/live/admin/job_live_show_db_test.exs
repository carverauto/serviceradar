defmodule ServiceRadarWebNGWeb.Admin.JobLiveShowDBTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest
  import ServiceRadarWebNG.AshTestHelpers, only: [admin_user_fixture: 0]

  alias ServiceRadar.Inventory.DeviceCleanupWorker
  alias ServiceRadar.Jobs.RefreshTraceSummariesWorker
  alias ServiceRadar.ObjectStore.RetentionWorker, as: ObjectStoreRetentionWorker
  alias ServiceRadar.Repo
  alias ServiceRadarWebNG.Jobs.JobCatalog

  @moduletag :web_ng_shared_fixture_db

  @refresh_trace_encoded_id "Y3JvbjpTZXJ2aWNlUmFkYXIuSm9icy5SZWZyZXNoVHJhY2VTdW1tYXJpZXNXb3JrZXI"

  setup do
    original_oban = Application.fetch_env(:serviceradar_core, Oban)

    config =
      Oban.Config.new(
        repo: Repo,
        plugins: [
          {Oban.Plugins.Cron,
           crontab: [
             {"*/2 * * * *", RefreshTraceSummariesWorker, queue: :maintenance},
             {"0 3 * * *", ObjectStoreRetentionWorker, args: %{"enabled" => true}, queue: :maintenance}
           ]}
        ]
      )

    Application.put_env(:serviceradar_core, Oban,
      repo: Repo,
      prefix: "platform",
      testing: :manual,
      queues: false,
      plugins: config.plugins
    )

    on_exit(fn ->
      case original_oban do
        {:ok, value} -> Application.put_env(:serviceradar_core, Oban, value)
        :error -> Application.delete_env(:serviceradar_core, Oban)
      end
    end)

    :ok
  end

  describe "JobCatalog DB-backed execution history" do
    test "returns recent runs, hourly stats, aggregated stats, and last_run_at for RefreshTraceSummariesWorker" do
      clear_worker_jobs!(RefreshTraceSummariesWorker)

      now = DateTime.utc_now()
      first_attempted = DateTime.shift(now, hour: -2)
      first_completed = DateTime.add(first_attempted, 1_000, :millisecond)

      second_attempted = DateTime.shift(now, hour: -1)
      second_completed = DateTime.add(second_attempted, 3_000, :millisecond)

      discarded_attempted = DateTime.shift(now, minute: -30)
      discarded_at = DateTime.add(discarded_attempted, 500, :millisecond)

      first_run =
        insert_oban_job!(
          worker: RefreshTraceSummariesWorker,
          queue: "maintenance",
          state: "completed",
          attempt: 1,
          max_attempts: 3,
          inserted_at: DateTime.shift(first_attempted, second: -10),
          scheduled_at: DateTime.shift(first_attempted, second: -5),
          attempted_at: first_attempted,
          completed_at: first_completed
        )

      second_run =
        insert_oban_job!(
          worker: RefreshTraceSummariesWorker,
          queue: "maintenance",
          state: "completed",
          attempt: 2,
          max_attempts: 3,
          inserted_at: DateTime.shift(second_attempted, second: -10),
          scheduled_at: DateTime.shift(second_attempted, second: -5),
          attempted_at: second_attempted,
          completed_at: second_completed
        )

      discarded_run =
        insert_oban_job!(
          worker: RefreshTraceSummariesWorker,
          queue: "maintenance",
          state: "discarded",
          attempt: 3,
          max_attempts: 3,
          inserted_at: DateTime.shift(discarded_attempted, second: -10),
          scheduled_at: DateTime.shift(discarded_attempted, second: -5),
          attempted_at: discarded_attempted,
          discarded_at: discarded_at,
          errors: [%{"at" => DateTime.to_iso8601(discarded_at), "attempt" => 3, "error" => "timeout"}]
        )

      recent_runs = JobCatalog.get_recent_runs(RefreshTraceSummariesWorker, limit: 10)
      assert Enum.map(recent_runs, & &1.id) == [discarded_run.id, second_run.id, first_run.id]

      hourly_stats = JobCatalog.get_execution_stats(RefreshTraceSummariesWorker, hours: 24)
      assert hourly_stats != []
      assert Enum.sum(Enum.map(hourly_stats, & &1.total)) == 3
      assert Enum.sum(Enum.map(hourly_stats, & &1.completed)) == 2
      assert Enum.sum(Enum.map(hourly_stats, & &1.failed)) == 1

      aggregated = JobCatalog.get_aggregated_stats(RefreshTraceSummariesWorker, hours: 24)
      assert aggregated.total == 3
      assert aggregated.completed == 2
      assert aggregated.failed == 1
      assert aggregated.retried == 2
      assert_in_delta aggregated.avg_duration_ms, 2_000.0, 0.1

      assert {:ok, job} = JobCatalog.get_job("cron:ServiceRadar.Jobs.RefreshTraceSummariesWorker")
      assert DateTime.compare(job.last_run_at, second_completed) == :eq
    end

    test "includes self-scheduling jobs by completion time and excludes unattempted future scheduled jobs" do
      clear_worker_jobs!(DeviceCleanupWorker)

      now = DateTime.utc_now()
      completed_attempted = DateTime.shift(now, minute: -5)
      completed_at = DateTime.add(completed_attempted, 250, :millisecond)
      future_scheduled = DateTime.shift(now, hour: 12)

      insert_oban_job!(
        worker: DeviceCleanupWorker,
        queue: "maintenance",
        state: "completed",
        attempt: 1,
        max_attempts: 3,
        inserted_at: DateTime.shift(now, hour: -30),
        scheduled_at: DateTime.shift(completed_attempted, second: -5),
        attempted_at: completed_attempted,
        completed_at: completed_at
      )

      insert_oban_job!(
        worker: DeviceCleanupWorker,
        queue: "maintenance",
        state: "scheduled",
        attempt: 0,
        max_attempts: 3,
        inserted_at: now,
        scheduled_at: future_scheduled,
        attempted_at: nil
      )

      hourly_stats = JobCatalog.get_execution_stats(DeviceCleanupWorker, hours: 24)
      assert [%{total: 1, completed: 1, failed: 0}] = hourly_stats

      aggregated = JobCatalog.get_aggregated_stats(DeviceCleanupWorker, hours: 24)
      assert aggregated.total == 1
      assert aggregated.completed == 1
      assert aggregated.failed == 0
      assert aggregated.retried == 0
      assert_in_delta aggregated.avg_duration_ms, 250.0, 0.1

      assert {:ok, job} = JobCatalog.get_job("self:ServiceRadar.Inventory.DeviceCleanupWorker")
      assert job.enabled == true
      assert DateTime.compare(job.last_run_at, completed_at) == :eq
      assert DateTime.compare(job.next_run_at, future_scheduled) == :eq
    end

    test "scopes manual ObjectStoreRetentionWorker last_run_at away from cron runs" do
      clear_worker_jobs!(ObjectStoreRetentionWorker)

      now = DateTime.utc_now()
      cron_completed = DateTime.shift(now, minute: -10)
      manual_completed = DateTime.shift(now, hour: -2)

      insert_oban_job!(
        worker: ObjectStoreRetentionWorker,
        queue: "maintenance",
        state: "completed",
        args: %{},
        attempt: 1,
        max_attempts: 3,
        inserted_at: DateTime.shift(cron_completed, second: -10),
        scheduled_at: DateTime.shift(cron_completed, second: -5),
        attempted_at: DateTime.shift(cron_completed, second: -2),
        completed_at: cron_completed
      )

      manual_run =
        insert_oban_job!(
          worker: ObjectStoreRetentionWorker,
          queue: "maintenance",
          state: "completed",
          args: %{"manual" => true},
          attempt: 1,
          max_attempts: 3,
          inserted_at: DateTime.shift(manual_completed, second: -10),
          scheduled_at: DateTime.shift(manual_completed, second: -5),
          attempted_at: DateTime.shift(manual_completed, second: -2),
          completed_at: manual_completed
        )

      assert {:ok, cron_job} = JobCatalog.get_job("cron:ServiceRadar.ObjectStore.RetentionWorker")
      assert DateTime.compare(cron_job.last_run_at, cron_completed) == :eq

      assert {:ok, manual_job} = JobCatalog.get_job("manual:object_store_release_retention")
      assert DateTime.compare(manual_job.last_run_at, manual_completed) == :eq

      assert [found_run] = JobCatalog.get_recent_runs(manual_job, limit: 10)
      assert found_run.id == manual_run.id
      assert %{total: 1, completed: 1, failed: 0} = JobCatalog.get_aggregated_stats(manual_job, hours: 24)
    end

    test "count_all_jobs/0 skips oban_jobs queries and list_all_jobs/0 batches metadata lookups" do
      clear_worker_jobs!(DeviceCleanupWorker)

      insert_oban_job!(
        worker: DeviceCleanupWorker,
        queue: "maintenance",
        state: "available",
        attempt: 0,
        max_attempts: 3,
        inserted_at: DateTime.utc_now(),
        scheduled_at: DateTime.utc_now()
      )

      test_pid = self()
      handler_id = {__MODULE__, :job_catalog_oban_queries, make_ref()}

      :ok =
        :telemetry.attach(
          handler_id,
          [:service_radar, :repo, :query],
          fn _event, _measurements, metadata, _config ->
            if metadata[:source] == "oban_jobs" and self() == test_pid do
              send(test_pid, {:oban_jobs_query, metadata[:query]})
            end
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      count = JobCatalog.count_all_jobs()
      refute_received {:oban_jobs_query, _}

      jobs = JobCatalog.list_all_jobs()
      assert count == length(jobs)

      oban_queries = drain_oban_queries([])
      assert length(oban_queries) in 1..3

      assert %{enabled: true, next_run_at: nil} =
               Enum.find(jobs, &(&1.id == "self:ServiceRadar.Inventory.DeviceCleanupWorker"))
    end
  end

  describe "/admin/jobs/:id LiveView show" do
    test "renders execution chart and recent runs, updates stats on chart_hours, and preserves chart_hours on refresh",
         %{conn: conn} do
      clear_worker_jobs!(RefreshTraceSummariesWorker)

      now = DateTime.utc_now()

      recent_attempted = DateTime.shift(now, hour: -1)
      recent_completed = DateTime.add(recent_attempted, 1_500, :millisecond)

      mid_attempted = DateTime.shift(now, hour: -12)
      mid_completed = DateTime.add(mid_attempted, 2_500, :millisecond)

      older_attempted = DateTime.shift(now, hour: -36)
      older_discarded = DateTime.add(older_attempted, 500, :millisecond)

      insert_oban_job!(
        worker: RefreshTraceSummariesWorker,
        queue: "maintenance",
        state: "completed",
        attempt: 1,
        max_attempts: 3,
        inserted_at: DateTime.shift(recent_attempted, second: -10),
        scheduled_at: DateTime.shift(recent_attempted, second: -5),
        attempted_at: recent_attempted,
        completed_at: recent_completed
      )

      insert_oban_job!(
        worker: RefreshTraceSummariesWorker,
        queue: "maintenance",
        state: "completed",
        attempt: 1,
        max_attempts: 3,
        inserted_at: DateTime.shift(mid_attempted, second: -10),
        scheduled_at: DateTime.shift(mid_attempted, second: -5),
        attempted_at: mid_attempted,
        completed_at: mid_completed
      )

      insert_oban_job!(
        worker: RefreshTraceSummariesWorker,
        queue: "maintenance",
        state: "discarded",
        attempt: 2,
        max_attempts: 3,
        inserted_at: DateTime.shift(older_attempted, second: -10),
        scheduled_at: DateTime.shift(older_attempted, second: -5),
        attempted_at: older_attempted,
        discarded_at: older_discarded,
        errors: [%{"at" => DateTime.to_iso8601(older_discarded), "attempt" => 2, "error" => "synthetic timeout"}]
      )

      user = admin_user_fixture()
      conn = log_in_user(conn, user)

      {:ok, lv, html} = live(conn, ~p"/admin/jobs/#{@refresh_trace_encoded_id}")

      assert html =~ "ServiceRadar.Jobs.RefreshTraceSummariesWorker"
      assert has_element?(lv, "svg rect.fill-success")
      assert has_element?(lv, "table tbody tr")
      refute html =~ "No data"
      refute html =~ "No executions in the selected time period"
      refute html =~ "No runs yet"
      assert html =~ "Last 24h"
      assert stat_value(html, "admin-job-stat-total") == "2"
      assert stat_value(html, "admin-job-stat-completed") == "2"
      assert stat_value(html, "admin-job-stat-failed") == "0"
      assert html =~ "100.0%"
      assert html =~ "2.0s"

      html_6h =
        lv
        |> element("select[phx-change='set_chart_hours']")
        |> render_change(%{"hours" => "6"})

      assert html_6h =~ "Last 6h"
      assert stat_value(html_6h, "admin-job-stat-total") == "1"
      assert stat_value(html_6h, "admin-job-stat-completed") == "1"
      assert html_6h =~ "1.5s"

      html_48h =
        lv
        |> element("select[phx-change='set_chart_hours']")
        |> render_change(%{"hours" => "48"})

      assert html_48h =~ "Last 48h"
      assert has_element?(lv, "svg rect.fill-error")
      assert stat_value(html_48h, "admin-job-stat-total") == "3"
      assert stat_value(html_48h, "admin-job-stat-completed") == "2"
      assert stat_value(html_48h, "admin-job-stat-failed") == "1"
      assert stat_value(html_48h, "admin-job-stat-retried") == "1"
      assert html_48h =~ "66.7%"
      assert html_48h =~ "2.0s"

      refreshed_html =
        lv
        |> element("button[phx-click='refresh']")
        |> render_click()

      assert refreshed_html =~ "Last 48h"
      assert stat_value(refreshed_html, "admin-job-stat-total") == "3"
      assert stat_value(refreshed_html, "admin-job-stat-failed") == "1"
    end
  end

  defp clear_worker_jobs!(worker) do
    worker_str = Oban.Worker.to_string(worker)
    Repo.delete_all(from(j in Oban.Job, where: j.worker == ^worker_str), prefix: "platform")
  end

  defp insert_oban_job!(attrs) do
    {worker, attrs} = Keyword.pop!(attrs, :worker)
    worker_str = Oban.Worker.to_string(worker)

    changes =
      attrs
      |> Map.new()
      |> Map.put(:worker, worker_str)
      |> Map.put_new(:args, %{})
      |> Map.put_new(:errors, [])

    %Oban.Job{}
    |> Ecto.Changeset.change(changes)
    |> Repo.insert!(prefix: "platform")
  end

  defp drain_oban_queries(acc) do
    receive do
      {:oban_jobs_query, query} -> drain_oban_queries([query | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp stat_value(html, stat_id) do
    [value_node] =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("##{stat_id} div.text-xl")
      |> Enum.to_list()

    value_node
    |> LazyHTML.text()
    |> String.trim()
  end
end
