if !Code.ensure_loaded?(ServiceRadar.TestSupport.TelemetryRows) do
  Code.require_file("../../../../../serviceradar_core/test/support/telemetry_rows.ex", __DIR__)
end

defmodule ServiceRadarWebNGWeb.DeviceLive.WorkloadMetricsDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import ServiceRadarWebNG.TestSupport.WebTestEnv, only: [put_env!: 2]

  alias Serviceradar.Metric.V1.IngestIdentity
  alias Serviceradar.Metric.V1.Metric
  alias Serviceradar.Metric.V1.MetricBatch
  alias Serviceradar.Metric.V1.MetricPoint
  alias Serviceradar.Metric.V1.MetricResource
  alias Serviceradar.Metric.V1.StringMapEntry
  alias ServiceRadar.TestSupport.TelemetryRows
  alias ServiceRadarWebNG.AshTestHelpers

  @moduletag :web_ng_shared_fixture_db

  setup do
    # All detail loaders share this test's one sandbox connection. When
    # the batch ends, cancelling a sibling mid-query drops that connection
    # before the page can read the workload rows.
    put_env!(:device_task_max_concurrency, 1)
  end

  test "the authorized API and device page show the same top 50 workloads from CNPG", %{conn: conn} do
    user = AshTestHelpers.admin_user_fixture()
    %{uid: uid} = AshTestHelpers.device_fixture()
    now = System.system_time(:nanosecond) - 1_000_000_000
    table = "#device-#{uid}-workloads"

    host = %Metric{
      name: "cpu.usage_percent",
      metric_type: "sysmon.cpu",
      kind: :METRIC_KIND_GAUGE,
      points: [%MetricPoint{value: 25.0, observed_at_unix_nano: now}]
    }

    publish(uid, "metrics.sysmon.sysmon_cpu.cpu_usage_percent", host)
    {:ok, empty, _} = live(log_in_user(conn, user), ~p"/devices/#{uid}")
    render_async(empty, 10_000)
    assert has_element?(empty, "#device-#{uid}-metric-window")
    refute has_element?(empty, table)

    # Over ten seconds the busiest slice consumes 15 CPU seconds (1.5 cores).
    points =
      for i <- 0..50,
          {at, raw} <- [{now - 10_000_000_000, 1_000_000}, {now, 1_000_000 + i * 300_000}] do
        %MetricPoint{
          observed_at_unix_nano: at,
          value: raw * 1.0,
          raw_value: Integer.to_string(raw),
          raw_value_type: :METRIC_VALUE_TYPE_UINT64,
          reset_anchor: "instance-#{i}",
          attributes: [%StringMapEntry{key: "cgroup_path", value: "/worker-#{i}.slice"}]
        }
      end

    publish(uid, "metrics.sysmon.sysmon_workload.workload_cpu_usage_usec", %Metric{
      name: "workload.cpu.usage_usec",
      metric_type: "sysmon.workload",
      kind: :METRIC_KIND_SUM,
      temporality: :METRIC_TEMPORALITY_CUMULATIVE,
      is_monotonic: true,
      unit: "us",
      points: points
    })

    response = conn |> log_in_api_user(user) |> get(~p"/api/devices/#{uid}/workloads")
    assert %{"data" => rows} = json_response(response, 200)
    assert length(rows) == 50
    assert [%{"name" => "/worker-50.slice", "cpu_cores" => 1.5, "memory_bytes" => nil} | _] = rows
    refute Enum.any?(rows, &(&1["name"] == "/worker-0.slice"))

    {:ok, view, _} = live(log_in_user(conn, user), ~p"/devices/#{uid}")
    render_async(view, 10_000)
    assert has_element?(view, "#{table} tbody tr:first-child th", "/worker-50.slice")
    assert has_element?(view, "#{table} tbody tr:first-child td:first-of-type", "1.50")
    assert has_element?(view, "#{table} tbody tr:nth-child(50)")
    refute has_element?(view, "#{table} tbody tr:nth-child(51)")
  end

  test "a device with only workload gauges still shows Workloads", %{conn: conn} do
    user = AshTestHelpers.admin_user_fixture()
    %{uid: uid} = AshTestHelpers.device_fixture()

    point = %MetricPoint{
      observed_at_unix_nano: System.system_time(:nanosecond) - 1_000_000_000,
      value: 7.0,
      raw_value: "7",
      raw_value_type: :METRIC_VALUE_TYPE_UINT64,
      reset_anchor: "worker-instance",
      attributes: [%StringMapEntry{key: "cgroup_path", value: "/example.slice"}]
    }

    publish(uid, "metrics.sysmon.sysmon_workload.workload_pids_current", %Metric{
      name: "workload.pids.current",
      metric_type: "sysmon.workload",
      kind: :METRIC_KIND_GAUGE,
      points: [point]
    })

    response = conn |> log_in_api_user(user) |> get(~p"/api/devices/#{uid}/workloads")
    assert %{"data" => [%{"name" => "/example.slice", "tasks" => 7, "cpu_cores" => nil}]} = json_response(response, 200)

    {:ok, view, _} = live(log_in_user(conn, user), ~p"/devices/#{uid}")
    render_async(view, 10_000)
    assert has_element?(view, "#device-#{uid}-workloads tbody th", "/example.slice")
    assert has_element?(view, "#device-#{uid}-workloads tbody td:nth-of-type(3)", "7")
  end

  defp publish(uid, subject, metric) do
    batch = %MetricBatch{
      schema_version: "serviceradar.metric.v1",
      resource: %MetricResource{agent_id: "agent-#{uid}", gateway_id: "test-gateway", device_id: uid},
      ingest_identity: %IngestIdentity{source: "sysmon-metrics", producer_kind: "agent-sysmon"},
      metrics: [metric]
    }

    :ok = TelemetryRows.publish("METRICS", subject, MetricBatch.encode(batch), [])
  end
end
