defmodule ServiceRadarWebNGWeb.ObservabilityHealthLiveTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  @moduletag :web_ng_shared_fixture_db

  setup :register_and_log_in_user

  setup do
    old_srql_module = Application.get_env(:serviceradar_web_ng, :srql_module)
    Application.put_env(:serviceradar_web_ng, :srql_module, __MODULE__.SRQLStub)
    Application.put_env(:serviceradar_web_ng, :observability_health_test_pid, self())

    on_exit(fn ->
      Application.delete_env(:serviceradar_web_ng, :observability_health_test_pid)

      if is_nil(old_srql_module) do
        Application.delete_env(:serviceradar_web_ng, :srql_module)
      else
        Application.put_env(:serviceradar_web_ng, :srql_module, old_srql_module)
      end
    end)

    :ok
  end

  @doc false
  def notify_skipped_query(query) do
    case Application.get_env(:serviceradar_web_ng, :observability_health_test_pid) do
      pid when is_pid(pid) -> send(pid, {:skipped_query_executed, query})
      _ -> :ok
    end
  end

  test "renders fleet observability health from anomaly and capacity sources", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/observability/health")
    html = render_async(view, 5_000)

    assert html =~ "Observability Health"
    assert html =~ "Anomaly findings"
    assert html =~ "At-risk capacity"
    assert html =~ "Capacity Runway"
    assert html =~ "Interface utilization anomaly"
    refute html =~ "Worst Forecasts"
    assert has_element?(view, "#findings-prev[disabled]")
    assert view |> element("#findings-next") |> render_click() =~ "Earlier reading"
    assert has_element?(view, "#findings-next[disabled]")
    assert view |> element("#findings-prev") |> render_click() =~ "Interface utilization anomaly"
    assert html =~ "WAN uplink"
    assert html =~ "Projected"
    refute html =~ "Impossible disk"
    refute html =~ "Negative disk"
    refute html =~ "No runway disk"
    assert has_element?(view, "a[href='/observability/health']", "Health")
    assert has_element?(view, "a[href*='sort%3Aforecasted_at%3Adesc']", "Refresh query")
    refute has_element?(view, "a[href*='status%3Aprojected']", "Refresh query")
    refute html =~ "Retired projection"
    refute html =~ "Expired projection"
    refute html =~ "at_risk%2Cexhaustion_projected"
    assert has_element?(view, "a[href*='event_type%3A%28anomaly%2Canomaly_detection%29']", "Open events")

    assert html =~ "3 series skipped in last 24h (top: no_projected_exhaustion 2, trend_not_significant 1)"
  end

  test "simultaneous CPU readings share one disclosure without hiding events on other hosts or recoveries", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/observability/health")
    render_async(view, 5000)
    assert has_element?(view, "details summary", "2 reports on this page")
    assert has_element?(view, "details summary", "Highest severity · High")
    assert has_element?(view, "details a[href='/events/host-reading']", "Host average · 42.5%")
    assert has_element?(view, "details a[href='/events/core-reading']", "Core 7")
    assert has_element?(view, "a[href='/events/closed-reading']", "Alert closed")
    refute has_element?(view, "details a[href='/events/closed-reading']")
    refute has_element?(view, "details a[href='/events/another-host']")
    refute has_element?(view, "details a[href='/events/later-reading']")
    assert has_element?(view, "a[href='/events/later-reading']", "Core 7")
    assert has_element?(view, "a[href='/events/another-host']", "Core 4")
    view |> element("#findings-next") |> render_click()
    refute has_element?(view, "details[id^=cpu-reports-]")
  end

  test "the default runway shows the newest forecast per resource, nearest exhaustion first", %{conn: conn} do
    Application.put_env(:serviceradar_web_ng, :srql_module, __MODULE__.SRQLStubHourlyRuns)

    {:ok, view, _html} = live(conn, ~p"/observability/health")
    html = render_async(view, 5_000)

    assert html =~ "Root disk"
    assert html =~ "75.10%"
    refute html =~ "62.30%"
    modal = view |> element("#capacity-row-1") |> render_click()
    assert modal =~ "Hourly disk usage"
    assert modal =~ "Warning at 80.00%"
    assert modal =~ "projected 97.30%"
    refute modal =~ "projected 90.10%"

    {wan_at, _} = :binary.match(html, "WAN uplink")
    {disk_at, _} = :binary.match(html, "Root disk")
    assert wan_at < disk_at

    # The default query is bounded to recent runs so retired projections cannot
    # linger for months.
    assert has_element?(view, "a[href*='time%3Alast_24h']", "Refresh query")
  end

  test "hides the skipped-series summary when no series were skipped", %{conn: conn} do
    Application.put_env(:serviceradar_web_ng, :srql_module, __MODULE__.SRQLStubNoSkips)

    {:ok, view, _html} = live(conn, ~p"/observability/health")
    html = render_async(view, 5_000)

    assert html =~ "Capacity Runway"
    refute html =~ "series skipped in last 24h"
    # The same bounded query covers skipped series.
    refute_received {:skipped_query_executed, "in:capacity_forecasts status:skipped" <> _rest}
  end

  test "does not run the skipped-series query when the runway table is large", %{conn: conn} do
    Application.put_env(:serviceradar_web_ng, :srql_module, __MODULE__.SRQLStubLargeRunwayNoSkips)

    {:ok, view, _html} = live(conn, ~p"/observability/health")
    html = render_async(view, 5_000)

    assert html =~ "Capacity Runway"
    assert html =~ "WAN uplink 5"
    refute html =~ "series skipped in last 24h"
    refute_received {:skipped_query_executed, _query}
  end

  defmodule SRQLStub do
    @moduledoc false

    defp cpu_event(id, host, transition, tags) do
      %{
        "severity" => if(tags == %{}, do: "High", else: "Medium"),
        "time" => "2025-03-10T18:30:00Z",
        "id" => id,
        "device" => %{"uid" => host},
        "unmapped" => %{
          "transition" => transition,
          "anomaly" => %{"sample_value" => 42.5},
          "source_identity" => %{
            "host_id" => host,
            "agent_id" => "collector-example",
            "metric_name" => "cpu.usage_percent",
            "tags" => tags
          }
        }
      }
    end

    def query("in:events event_type:(anomaly,anomaly_detection) time:last_24h sort:time:desc,id:desc limit:25", %{
          cursor: "older"
        }) do
      {:ok, %{"results" => [%{"finding_title" => "Earlier reading", "time" => "2025-01-01T02:00:00Z"}]}}
    end

    def query("in:events event_type:(anomaly,anomaly_detection)" <> _rest, _opts) do
      {:ok,
       %{
         "results" => [
           Map.put(
             cpu_event("later-reading", "alpha.example", "open", %{"core_id" => "7"}),
             "time",
             "2025-03-10T18:31:00Z"
           ),
           cpu_event("core-reading", "alpha.example", "open", %{"core_id" => "7"}),
           cpu_event("another-host", "beta.example", "open", %{"core_id" => "4"}),
           cpu_event("host-reading", "alpha.example", "open", %{}),
           cpu_event("closed-reading", "alpha.example", "clear", %{"core_id" => "6"}),
           %{
             "time" => "2026-06-13T10:00:00Z",
             "severity" => "High",
             "source_type" => "anomaly_detection",
             "finding_title" => "Interface utilization anomaly",
             "device" => %{"name" => "edge-rtr-1"}
           }
         ],
         "pagination" => %{"next_cursor" => "older"}
       }}
    end

    def query("in:events rollup_stats:anomaly_findings" <> _rest, _opts) do
      {:ok,
       %{
         "results" => [
           %{"total" => 2, "anomalies" => 1, "at_risk" => 1, "critical" => 0, "high" => 1}
         ]
       }}
    end

    def query("in:capacity_forecasts time:" <> _rest, _opts) do
      {:ok,
       %{
         "results" => [
           %{
             "resource_id" => "dev-1",
             "resource_key" => "disk:/",
             "metric_name" => "disk.used_percent",
             "resource_label" => "Retired projection",
             "status" => "projected",
             "forecasted_at" => "2026-06-13T08:00:00Z",
             "projected_exhaustion_at" => "2026-06-17T10:00:00Z"
           },
           %{
             "resource_key" => "disk:/expired",
             "resource_label" => "Expired projection",
             "status" => "projected",
             "forecasted_at" => "2026-06-13T08:00:00Z",
             "projected_exhaustion_at" => "2026-06-10T10:00:00Z"
           },
           %{
             "forecasted_at" => "2026-06-13T09:30:00Z",
             "resource_id" => "dev-1",
             "resource_key" => "disk:/",
             "metric_name" => "disk.used_percent",
             "status" => "skipped",
             "skip_reason" => "no_projected_exhaustion"
           },
           # Second run for the same series must not double-count.
           %{
             "forecasted_at" => "2026-06-13T08:30:00Z",
             "resource_id" => "dev-1",
             "resource_key" => "disk:/",
             "metric_name" => "disk.used_percent",
             "status" => "skipped",
             "skip_reason" => "no_projected_exhaustion"
           },
           %{
             "forecasted_at" => "2026-06-13T09:30:00Z",
             "resource_id" => "dev-2",
             "resource_key" => "memory:host",
             "metric_name" => "memory.used_percent",
             "status" => "skipped",
             "skip_reason" => "no_projected_exhaustion"
           },
           %{
             "forecasted_at" => "2026-06-13T09:30:00Z",
             "resource_id" => "dev-3",
             "resource_key" => "cpu:host",
             "metric_name" => "cpu.usage_percent",
             "status" => "skipped",
             "skip_reason" => "trend_not_significant"
           },
           %{
             "forecasted_at" => "2026-06-13T09:00:00Z",
             "resource_key" => "interface:edge-rtr-1:wan",
             "resource_label" => "WAN uplink",
             "metric_name" => "ifHCOutOctets",
             "status" => "projected",
             "current_value" => 72.4,
             "projected_value" => 96.8,
             "exhaustion_threshold" => 95.0,
             "projected_exhaustion_at" => "2026-06-20T12:00:00Z"
           },
           %{
             "forecasted_at" => "2026-06-13T09:00:00Z",
             "resource_key" => "disk:bad-high",
             "resource_label" => "Impossible disk",
             "metric_name" => "usage_percent",
             "status" => "projected",
             "current_value" => 73.61,
             "projected_value" => 239.18,
             "exhaustion_threshold" => 80.0,
             "projected_exhaustion_at" => "2026-06-20T12:00:00Z",
             "metadata" => %{"forecast_value_unit" => "percent"}
           },
           %{
             "forecasted_at" => "2026-06-13T09:00:00Z",
             "resource_key" => "disk:bad-negative",
             "resource_label" => "Negative disk",
             "metric_name" => "usage_percent",
             "status" => "projected",
             "current_value" => 75.85,
             "projected_value" => -400.45,
             "exhaustion_threshold" => 80.0,
             "projected_exhaustion_at" => "2026-06-20T12:00:00Z",
             "metadata" => %{"forecast_value_unit" => "percent"}
           },
           %{
             "forecasted_at" => "2026-06-13T09:00:00Z",
             "resource_key" => "disk:no-runway",
             "resource_label" => "No runway disk",
             "metric_name" => "usage_percent",
             "status" => "projected",
             "current_value" => 75.85,
             "projected_value" => 70.45,
             "exhaustion_threshold" => 80.0,
             "projected_exhaustion_at" => nil,
             "metadata" => %{"forecast_value_unit" => "percent"}
           }
         ]
       }}
    end
  end

  defmodule SRQLStubHourlyRuns do
    @moduledoc false
    def query("in:timeseries_metric_disk_hourly " <> _, %{scope: scope}) when not is_nil(scope) do
      rows =
        for {hour, usage} <- [{"08", 74.9}, {"09", 75.1}] do
          %{"device_id" => "dev-1", "mount_point" => "/", "bucket" => "2026-06-13T#{hour}:00:00Z", "avg_value" => usage}
        end

      {:ok, %{"results" => rows}}
    end

    # Two hourly runs for the same disk plus one other resource: the runway must
    # show each resource once (its newest run) and order by exhaustion.
    def query("in:capacity_forecasts status:skipped" <> _rest, _opts), do: {:ok, %{"results" => []}}

    def query("in:capacity_forecasts time:" <> _rest, _opts) do
      disk = %{
        "resource_id" => "dev-1",
        "resource_key" => "disk_usage:dev-1:/",
        "metric_class" => "disk",
        "window_started_at" => "2026-06-13T08:00:00Z",
        "window_ended_at" => "2026-06-13T09:00:00Z",
        "resource_label" => "Root disk",
        "metric_name" => "usage_percent",
        "status" => "projected",
        "current_value" => 75.1,
        "exhaustion_threshold" => 80.0,
        "metadata" => %{"forecast_value_unit" => "percent"}
      }

      {:ok,
       %{
         "results" => [
           Map.merge(disk, %{
             "forecasted_at" => "2026-06-13T08:00:00Z",
             "current_value" => 62.3,
             "projected_value" => 90.1,
             "projected_exhaustion_at" => "2026-06-24T12:00:00Z"
           }),
           Map.merge(disk, %{
             "forecasted_at" => "2026-06-13T09:00:00Z",
             "projected_value" => 97.3,
             "projected_exhaustion_at" => "2026-06-25T12:00:00Z"
           }),
           %{
             "forecasted_at" => "2026-06-13T09:00:00Z",
             "resource_id" => "dev-2",
             "resource_key" => "interface:edge-rtr-1:wan",
             "resource_label" => "WAN uplink",
             "metric_name" => "ifHCOutOctets",
             "status" => "projected",
             "current_value" => 72.4,
             "projected_value" => 96.8,
             "exhaustion_threshold" => 95.0,
             "projected_exhaustion_at" => "2026-06-20T12:00:00Z"
           }
         ]
       }}
    end

    def query(query, opts), do: ServiceRadarWebNGWeb.ObservabilityHealthLiveTest.SRQLStub.query(query, opts)
  end

  defmodule SRQLStubNoSkips do
    @moduledoc false

    def query("in:capacity_forecasts time:" <> _rest, _opts), do: {:ok, %{"results" => []}}

    def query("in:capacity_forecasts status:skipped" <> _rest = query, _opts) do
      ServiceRadarWebNGWeb.ObservabilityHealthLiveTest.notify_skipped_query(query)
      {:ok, %{"results" => []}}
    end

    def query(query, opts), do: ServiceRadarWebNGWeb.ObservabilityHealthLiveTest.SRQLStub.query(query, opts)
  end

  defmodule SRQLStubLargeRunwayNoSkips do
    @moduledoc false

    def query("in:capacity_forecasts status:skipped" <> _rest = query, _opts) do
      ServiceRadarWebNGWeb.ObservabilityHealthLiveTest.notify_skipped_query(query)
      {:ok, %{"results" => []}}
    end

    def query("in:capacity_forecasts time:" <> _rest, _opts) do
      results =
        Enum.map(1..5, fn index ->
          %{
            "forecasted_at" => "2026-06-13T09:00:00Z",
            "resource_key" => "interface:edge-rtr-#{index}:wan",
            "resource_label" => "WAN uplink #{index}",
            "metric_name" => "ifHCOutOctets",
            "status" => "projected",
            "current_value" => 72.4,
            "projected_value" => 96.8,
            "exhaustion_threshold" => 95.0,
            "projected_exhaustion_at" => "2026-06-20T12:00:00Z"
          }
        end)

      {:ok, %{"results" => results}}
    end

    def query(query, opts), do: ServiceRadarWebNGWeb.ObservabilityHealthLiveTest.SRQLStub.query(query, opts)
  end

  test "an episode search opens its recorded history through the same scoped SRQL page", %{conn: conn} do
    Application.put_env(:serviceradar_web_ng, :srql_module, __MODULE__.AnomalyStub)
    query = "in:anomaly_episodes status:open limit:10"
    {:ok, view, _html} = live(conn, ~p"/observability/anomalies?#{%{q: query}}")

    assert has_element?(view, ".sr-ui-table-shell table.sr-ui-table td", "example-metric")
    assert has_element?(view, ~s|a[href="/devices/sample-a"]|, "router.example.com")
    view |> element("a", "View history") |> render_click()
    assert has_element?(view, "h1", "Anomaly transitions")
    assert has_element?(view, "td", "Seasonal deviation")
    assert has_element?(view, "td details", "Score 4.25")
    assert has_element?(view, "td", "100.00 packets/s")
    assert has_element?(view, "td", "Sudden change")
    assert has_element?(view, "td", "Closed")
  end

  defmodule AnomalyStub do
    @moduledoc false
    def query(~s|in:devices uid:("sample-a") limit:1|, %{scope: %{user: %{}}}) do
      {:ok, %{"results" => [%{"uid" => "sample-a", "hostname" => "router.example.com"}]}}
    end

    def query("in:anomaly_episodes status:open" <> _, %{scope: %{user: %{}}}) do
      {:ok, %{"results" => [%{"episode_uid" => "case-a", "device_uid" => "sample-a", "metric_name" => "example-metric"}]}}
    end

    def query(~s(in:anomaly_transitions episode_uid:"case-a") <> _, %{scope: %{user: %{}}}) do
      {:ok,
       %{
         "results" => [
           %{
             "device_uid" => "sample-a",
             "reason" => "Seasonal deviation",
             "score" => 4.25,
             "metric_name" => "ifOutUcastPkts",
             "transition" => "clear",
             "detector" => "spike",
             "sample_value" => 100
           }
         ]
       }}
    end
  end
end
