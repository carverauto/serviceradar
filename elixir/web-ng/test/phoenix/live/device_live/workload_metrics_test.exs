defmodule ServiceRadarWebNGWeb.DeviceLive.WorkloadMetricsTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNG.Devices.WorkloadMetrics
  alias ServiceRadarWebNGWeb.Api.DeviceWorkloadsController
  alias ServiceRadarWebNGWeb.DeviceLive.MetricSectionComponents

  @moduletag :db_free
  @uid "sr:sample-workload"
  @base ~U[2025-01-01 00:00:00Z]

  defp point(name, seconds, value, anchor \\ "one") do
    %{
      "metric_type" => "sysmon.workload",
      "metric_name" => "workload." <> name,
      "timestamp" => DateTime.to_iso8601(DateTime.shift(@base, second: seconds)),
      "partition" => "default",
      "uid" => @uid,
      "agent_id" => "sample-agent",
      "tags" => %{"cgroup_path" => "/example.slice"},
      "metadata" => %{"raw_value" => Integer.to_string(value), "reset_anchor" => anchor},
      "value" => value * 1.0
    }
  end

  test "the latest matching pair yields CPU cores, exact I/O rates and current gauges" do
    base = Integer.pow(2, 60)

    rows = [
      point("cpu.usage_usec", 10, 15_000_000),
      point("cpu.usage_usec", 0, 0),
      point("io.rbytes", 0, base),
      point("io.rbytes", 10, base + 15),
      point("io.rbytes", 10, base + 15),
      point("memory.current", 0, 2048),
      point("memory.current", 10, 1024),
      point("pids.current", 10, 0),
      Map.put(point("memory.current", 11, 7), "uid", "sr:other")
    ]

    assert [row] = WorkloadMetrics.summarize(rows, @uid)
    assert row.cpu_cores == 1.5
    assert row.read_bytes_per_second == 1.5
    assert is_nil(row.write_bytes_per_second)
    assert row.memory_bytes == 1024
    assert row.tasks == 0
    assert row.name == "/example.slice"
    assert row.observed_at == ~U[2025-01-01 00:00:10.000000Z]
  end

  test "warehouse JSON text and UTC timestamps yield the same observations as native columns" do
    native = point("memory.current", 10, 654_321)

    warehouse =
      native
      |> Map.delete("uid")
      |> Map.put("device_id", @uid)
      |> Map.put("timestamp", "2025-01-01 00:00:10")
      |> Map.update!("tags", &Jason.encode!/1)
      |> Map.update!("metadata", &Jason.encode!/1)

    assert [row] = WorkloadMetrics.summarize([warehouse], @uid)
    assert [row] == WorkloadMetrics.summarize([native], @uid)

    for key <- ["metadata", "tags"], bad <- ["broken", "[]", nil] do
      assert [] == WorkloadMetrics.summarize([Map.put(warehouse, key, bad)], @uid)
    end
  end

  test "a replacement, drop, missing interval, or stale baseline never manufactures a rate" do
    for points <- [
          [point("io.rbytes", 3, 999, "replacement")],
          [point("io.rbytes", 5, 2)],
          [point("memory.current", 5, 100), point("io.rbytes", 10, 27)],
          [point("io.rbytes", 305, 20)]
        ] do
      assert [row] = WorkloadMetrics.summarize([point("io.rbytes", 0, 10) | points], @uid)
      assert is_nil(row.read_bytes_per_second)
    end
  end

  test "identical paths on different agent identities never share a baseline" do
    rows = [
      point("cpu.usage_usec", 0, 5),
      Map.put(point("cpu.usage_usec", 10, 23), "agent_id", "another-agent"),
      Map.put(point("cpu.usage_usec", 20, 40), "partition", "other")
    ]

    result = WorkloadMetrics.summarize(rows, @uid)
    assert length(result) == 3
    assert Enum.all?(result, &is_nil(&1.cpu_cores))
  end

  test "a Docker sample displays Compose context and escaped names, with unavailable rates left blank" do
    rows =
      for {metric, value} <- [{"memory.current", 1024}, {"pids.current", 3}] do
        metric
        |> point(12, value)
        |> Map.put("tags", %{"container_id" => String.duplicate("c", 64)})
        |> update_in(
          ["metadata"],
          &Map.merge(&1, %{"container_name" => "<example>", "compose_project" => "demo", "compose_service" => "worker"})
        )
      end

    [row] = WorkloadMetrics.summarize(rows, @uid)
    section = %{title: "Workloads", subtitle: "Last 15 min", rows: [row], key: "workloads", error: nil}

    html =
      render_component(&MetricSectionComponents.metric_sections_content/1,
        device_uid: @uid,
        sections: [section],
        timezone: "Etc/UTC"
      )

    assert html =~ "&lt;example&gt;"
    refute html =~ "<example>"
    assert html =~ "demo / worker"
    assert html =~ "1.0 KiB"
    assert html =~ "CPU cores"
    assert html =~ "—"
  end

  test "a device without workload measurements has no resource table" do
    assert [] == WorkloadMetrics.summarize([%{}, point("unknown", 0, 0)], @uid)

    html =
      render_component(&MetricSectionComponents.metric_sections_content/1,
        device_uid: @uid,
        sections: [],
        timezone: "Etc/UTC"
      )

    refute html =~ "Workloads"
  end

  test "the HTTP surface requires both device and metric visibility before looking up the device" do
    for permissions <- [[], ["devices.view"], ["observability.metrics.view"]] do
      conn =
        Phoenix.ConnTest.build_conn()
        |> Plug.Conn.assign(:current_scope, %{permissions: MapSet.new(permissions)})
        |> DeviceWorkloadsController.index(%{"uid" => @uid})

      assert conn.status == 403
    end
  end
end
