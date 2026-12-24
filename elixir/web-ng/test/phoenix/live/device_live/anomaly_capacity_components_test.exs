defmodule ServiceRadarWebNGWeb.DeviceLive.AnomalyCapacityComponentsTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNGWeb.Dashboard.Plugins.Timeseries
  alias ServiceRadarWebNGWeb.DeviceLive.AnomalyCapacityComponents
  alias ServiceRadarWebNGWeb.DeviceLive.AnomalyCapacityData

  @moduletag :db_free

  defmodule DiskQuery do
    @moduledoc false
    def query("in:timeseries_metrics " <> query, %{scope: :reader}) do
      send(self(), {:memory_query, query})

      rows =
        for id <- ["example", "another"], hour <- ["02", "03"] do
          %{"timestamp" => "2025-05-01T#{hour}:00:00Z", "series" => id, "value" => 48.0}
        end

      {:ok, %{"results" => rows}}
    end

    def query(query, %{scope: :reader, limit: 5000}) do
      send(self(), {:disk_query, query})

      row = %{
        "device_id" => "example",
        "mount_point" => "/archive:a",
        "avg_value" => 52.0,
        "bucket" => "2025-05-01T03:00:00Z"
      }

      {:ok,
       %{
         "results" => [
           row,
           %{row | "mount_point" => "/", "avg_value" => 11.0},
           %{row | "device_id" => "other"},
           %{row | "bucket" => "2025-05-01T02:00:00Z", "avg_value" => 51.0}
         ]
       }}
    end
  end

  test "memory history selects the same device and hourly averages as the forecast" do
    row = %{
      "resource_id" => "example",
      "metric_class" => "memory",
      "window_started_at" => "2025-05-01T02:00:00Z",
      "window_ended_at" => "2025-05-01T03:00:00Z"
    }

    assert [%{panels: [%{assigns: chart}]}] = AnomalyCapacityData.forecast_history(DiskQuery, row, :reader)
    assert_received {:memory_query, query}
    assert query =~ ~s|metric_name:"memory.used_percent" device_id:"example"|
    assert query =~ "bucket:1h agg:avg series:uid"
    assert [{"Hourly memory usage", [{_, 48.0}, {_, 48.0}]}] = chart.series_points
  end

  test "disk forecast uses the selected mount and the full hourly window without a device fallback" do
    row = %{
      "resource_id" => "example",
      "resource_key" => "disk_usage:example:/archive:a",
      "resource_label" => "example / /archive:a",
      "metric_class" => "disk",
      "status" => "projected",
      "value_unit" => "%",
      "current_value" => 52.0,
      "exhaustion_threshold" => 75.0,
      "lower_bound" => 100.0,
      "upper_bound" => 100.0,
      "forecasted_at" => "2025-05-01T03:10:00Z",
      "projected_exhaustion_at" => "2025-05-09T03:10:00Z",
      "window_started_at" => "2025-05-01T02:00:00Z",
      "window_ended_at" => "2025-05-01T03:00:00Z"
    }

    sections = AnomalyCapacityData.forecast_history(DiskQuery, row, :reader)
    assert_received {:disk_query, query}

    assert query =~
             ~s|in:timeseries_metric_disk_hourly metric_type:"sysmon.disk" metric_name:"disk.used_percent" device_id:"example" mount_point:"/archive:a"|

    assert query =~ "time:[2025-05-01T02:00:00Z,2025-05-01T03:00:01Z]"

    assert [%{panels: [%{assigns: chart}]}] = sections
    assert [{_, [{_, 51.0}, {_, 52.0}]}] = chart.series_points
    assert [%{value: 75.0}] = chart.reference_lines

    assert [] == AnomalyCapacityData.forecast_history(DiskQuery, Map.delete(row, "resource_key"), :reader)
    refute_received {:disk_query, _}

    html =
      render_component(&AnomalyCapacityComponents.anomaly_capacity_section/1,
        overview: %{AnomalyCapacityData.empty() | capacity_rows: [row]},
        metric_sections: sections,
        detail: %{kind: "capacity", row: row},
        timezone: "Etc/UTC"
      )

    assert html =~ "Hourly disk usage"
    assert html =~ "52.0%"
    assert html =~ "Warning at 75.00%"
    assert html =~ "in about 8 days"
    refute html =~ "100.00% to 100.00%"
  end

  test "shows the mount and memory without an empty forecast table or a device identifier" do
    row = %{
      "status" => "skipped",
      "resource_id" => "sr:example",
      "resource_label" => "sr:example",
      "resource_type" => "memory",
      "skip_reason" => "exhaustion_beyond_history_cap"
    }

    disk = %{
      row
      | "resource_type" => "disk",
        "resource_label" => "sr:example / /archive",
        "skip_reason" => "no_projected_exhaustion"
    }

    overview = %{AnomalyCapacityData.empty() | status: :ok, capacity_rows: [row, disk]}

    html =
      render_component(&AnomalyCapacityComponents.anomaly_capacity_section/1, overview: overview, timezone: "Etc/UTC")

    assert html =~ "/archive"
    assert html =~ "Too far ahead to estimate reliably"
    assert html =~ "Current trend stays below the limit"
    refute html =~ "sr:example"
    refute html =~ "No projected capacity"
  end

  test "separates insufficient seasonal history from a missing evaluation" do
    html =
      render_component(&AnomalyCapacityComponents.seasonal_coverage/1,
        delivery: %{
          recorded_at: ~U[2025-03-09 12:05:00Z],
          metadata: %{
            "assignments" => 3,
            "assignments_with_baselines" => 0,
            "incompatible_assignments" => 3,
            "series" => 0
          }
        },
        coverage: [%{source: "cpu_seasonal", total: 6, insufficient: 4, last_evaluated_at: ~N[2025-03-09 12:00:00]}],
        timezone: "Etc/UTC"
      )

    assert html =~ "0 of 3 agents"
    assert html =~ "Upgrade the anomaly add-on"
    assert html =~ "more history"
    assert html =~ "6 series checked"
    assert html =~ "4 with insufficient history"
    assert html =~ "No recent evaluations available"
    assert html =~ "coverage-cpu_seasonal"
    refute html =~ "coverage-memory_seasonal"
  end

  @weekly_messages %{
    unavailable: "Agent coverage is unavailable",
    no_agents: "No agents run the anomaly add-on",
    upgrade: "Upgrade the anomaly add-on",
    failed: "Some measurements could not be loaded",
    no_history: "No measurements qualified",
    check_agents: "Check which agents monitor these devices",
    refresh: "Last refresh"
  }

  defp render_weekly(metadata) do
    delivery = if metadata, do: %{recorded_at: ~U[2025-03-09 12:05:00Z], metadata: metadata}

    render_component(&AnomalyCapacityComponents.seasonal_coverage/1,
      delivery: delivery,
      coverage: [],
      timezone: "Etc/UTC"
    )
  end

  defp heartbeat(overrides) do
    Map.merge(
      %{
        "assignments" => 2,
        "assignments_with_baselines" => 0,
        "incompatible_assignments" => 0,
        "series" => 0,
        "qualified_series" => 0,
        "failed_sources" => []
      },
      overrides
    )
  end

  # Each case names the operator situation and the only advice that is true for it.
  test "weekly comparison advice matches the recorded delivery outcome" do
    cases = [
      {"no heartbeat yet", nil, [:unavailable]},
      {"heartbeat without coverage counts", %{"series" => 4}, [:unavailable]},
      {"non-integer assignment count", heartbeat(%{"assignments" => nil}), [:unavailable]},
      {"no agents run the add-on", heartbeat(%{"assignments" => 0, "qualified_series" => 3}), [:no_agents, :refresh]},
      {"no agents and every source failed",
       heartbeat(%{"assignments" => 0, "failed_sources" => ["interface_if_in_octets_seasonal"]}),
       [:no_agents, :failed, :refresh]},
      {"valid but empty history", heartbeat(%{}), [:no_history, :refresh]},
      {"failed source with nothing qualified", heartbeat(%{"failed_sources" => ["cpu_seasonal"]}), [:failed, :refresh]},
      {"every agent runs an old add-on", heartbeat(%{"incompatible_assignments" => 2, "qualified_series" => 5}),
       [:upgrade, :refresh]},
      {"some agents run an old add-on", heartbeat(%{"incompatible_assignments" => 1, "qualified_series" => 5}),
       [:upgrade, :check_agents, :refresh]},
      {"qualified interfaces no agent polls", heartbeat(%{"series" => 0, "qualified_series" => 7}),
       [:check_agents, :refresh]},
      {"older heartbeat without a qualified count", Map.delete(heartbeat(%{"series" => 2}), "qualified_series"),
       [:check_agents, :refresh]},
      {"partial coverage", heartbeat(%{"assignments_with_baselines" => 1, "series" => 3, "qualified_series" => 3}),
       [:refresh]},
      {"full coverage", heartbeat(%{"assignments_with_baselines" => 2, "series" => 3, "qualified_series" => 3}),
       [:refresh]}
    ]

    for {name, metadata, expected} <- cases do
      html = render_weekly(metadata)

      for {key, text} <- @weekly_messages do
        if key in expected,
          do: assert(html =~ text, "#{name}: expected #{key}"),
          else: refute(html =~ text, "#{name}: unexpected #{key}")
      end
    end
  end

  test "weekly comparison advice never contradicts itself across delivery states" do
    for total <- [0, 1, 3],
        covered <- [0, 1, 3],
        covered <= total,
        incompatible <- [0, 1, 3],
        incompatible + covered <= total,
        qualified <- [0, 2],
        failed <- [[], ["memory_seasonal"]] do
      html =
        render_weekly(
          heartbeat(%{
            "assignments" => total,
            "assignments_with_baselines" => covered,
            "incompatible_assignments" => incompatible,
            "series" => min(qualified, covered),
            "qualified_series" => qualified,
            "failed_sources" => failed
          })
        )

      scenario = inspect({total, covered, incompatible, qualified, failed})
      assert html =~ @weekly_messages.refresh, scenario
      refute html =~ @weekly_messages.unavailable, scenario
      refute html =~ @weekly_messages.no_history and html =~ @weekly_messages.check_agents, scenario
      refute html =~ @weekly_messages.no_history and html =~ @weekly_messages.failed, scenario
      assert html =~ @weekly_messages.failed == (failed != []), scenario
      assert html =~ @weekly_messages.upgrade == incompatible > 0, scenario
      if covered > 0, do: refute(html =~ @weekly_messages.check_agents, scenario)
    end
  end

  test "renders actionable anomaly and capacity rows with operator detail" do
    anomaly = %{
      "id" => "event-1",
      "finding_uid" => "finding-1",
      "finding_title" => "CPU saturation",
      "message" => "raw verdict reason should be secondary",
      "metric_class" => "cpu",
      "metric_name" => "cpu.usage_percent",
      "metric_value" => 97.5,
      "threshold_value" => 90.0,
      "score" => 4.2,
      "series_key" => "partition:agent:cpu0",
      "interface_uid" => "if-router-1-1",
      "if_index" => 1,
      "device_label" => "router-1",
      "severity" => "High",
      "status" => "anomaly_open",
      "anomaly_disposition" => %{
        "action" => "escalate",
        "seasonal_disposition" => "seasonal_breach",
        "seasonal_status" => "breach",
        "seasonal_score" => 4.8,
        "seasonal_window_started_at" => "2026-06-19T00:00:00Z",
        "seasonal_window_ended_at" => "2026-06-19T01:00:00Z",
        "seasonal_evaluated_at" => "2026-06-19T01:05:00Z",
        "reason" => "central_seasonal_breach"
      },
      "time" => "2026-06-19T00:00:00Z"
    }

    capacity = %{
      "resource_label" => "Filesystem /",
      "resource_key" => "disk:/",
      "resource_id" => "router-1",
      "metric_name" => "disk.used_percent",
      "metric_class" => "disk",
      "value_unit" => "percent",
      "status" => "projected",
      "model" => "holt_winters",
      "sample_count" => 168,
      "forecasted_at" => "2026-06-19T00:00:00Z",
      "current_value" => 72.5,
      "projected_value" => 91.2,
      "projected_exhaustion_at" => "2026-06-20T00:00:00Z",
      "exhaustion_threshold" => 95.0,
      "confidence" => 0.82,
      "lower_bound" => 88.1,
      "upper_bound" => 93.4,
      "window_started_at" => "2026-06-12T00:00:00Z",
      "window_ended_at" => "2026-06-19T00:00:00Z"
    }

    overview = %{
      status: :ok,
      anomaly_rows: [anomaly],
      capacity_rows: [capacity],
      anomaly_query: "in:events limit:20",
      capacity_query: "in:capacity_forecasts limit:12",
      anomaly_filter: %{field: "service_radar_device_uid", label: "device", value: "router-1"},
      capacity_filter: %{field: "resource_id", label: "device", value: "router-1"},
      anomaly_error: nil,
      capacity_error: nil,
      metric_statuses: []
    }

    html =
      render_component(&AnomalyCapacityComponents.anomaly_capacity_section/1,
        overview: overview,
        detail: %{kind: "anomaly", row: anomaly},
        timezone: "Etc/UTC"
      )

    assert html =~ ~s(phx-click="open_anomaly_capacity_detail")
    assert html =~ ~s(phx-value-kind="anomaly")
    assert html =~ ~s(phx-value-kind="capacity")
    assert html =~ ~s(title="finding-1")
    assert html =~ "CPU saturation"
    assert html =~ "raw verdict reason should be secondary"
    assert html =~ "cpu.usage_percent"
    assert html =~ "value 97.50"
    assert html =~ "score 4.20"
    assert html =~ "disk.used_percent"
    assert html =~ "percent"
    assert html =~ "headroom 22.50%"
    assert html =~ "Finding UID"
    assert html =~ "partition:agent:cpu0"

    capacity_html =
      render_component(&AnomalyCapacityComponents.anomaly_capacity_section/1,
        overview: overview,
        detail: %{kind: "capacity", row: capacity},
        timezone: "Etc/UTC"
      )

    assert capacity_html =~ "Capacity forecast"
    assert capacity_html =~ "projected 91.20%"
    assert capacity_html =~ "headroom 22.50%"
    assert capacity_html =~ "Forecasted"
    assert capacity_html =~ "Projected crossing"
    assert capacity_html =~ "Confidence"
    assert capacity_html =~ "168 observations"
    assert capacity_html =~ "88.10% to 93.40%"
    refute capacity_html =~ "PI coverage"
  end

  test "decodes v2 series identity and uses source identity tags in finding details" do
    series_key =
      Enum.join(
        [
          "v2",
          series_component("partition", "demo"),
          series_component("class", "sysmon"),
          series_component("family", "cpu"),
          series_component("identity", "sr:ns03"),
          series_component("if_index", "20"),
          series_tag_component("core_id", "20"),
          series_tag_component("label", "CPU20")
        ],
        ":"
      )

    anomaly = %{
      "id" => "event-1",
      "finding_uid" => "finding-1",
      "finding_title" => "CPU saturation",
      "metric_class" => "sysmon.cpu",
      "metric_name" => "cpu.usage_percent",
      "metric_value" => 97.5,
      "score" => 8.2,
      "series_key" => series_key,
      "severity" => "High",
      "status" => "anomaly_open",
      "state" => "confirmed",
      "time" => "2026-06-19T00:00:00Z",
      "metadata" => %{
        "source_identity" => %{
          "tags" => %{"core_id" => "20", "label" => "CPU20"}
        }
      }
    }

    overview = %{
      status: :ok,
      anomaly_rows: [anomaly],
      capacity_rows: [],
      anomaly_query: "in:events limit:20",
      capacity_query: "in:capacity_forecasts limit:12",
      anomaly_filter: %{field: "service_radar_device_uid", label: "device", value: "router-1"},
      capacity_filter: %{field: "resource_id", label: "device", value: "router-1"},
      anomaly_error: nil,
      capacity_error: nil,
      metric_statuses: []
    }

    html =
      render_component(&AnomalyCapacityComponents.anomaly_capacity_section/1,
        overview: overview,
        detail: %{kind: "anomaly", row: anomaly},
        timezone: "Etc/UTC"
      )

    assert html =~ "demo | sysmon/cpu | sr:ns03 | ifIndex 20 | core_id=20 | label=CPU20"
    assert html =~ "CPU20 / ifIndex 20"
    assert html =~ "CPU20 (core 20)"
    assert html =~ ~s(title="#{series_key}")
  end

  test "renders selected edge findings with distinct value and observed-time labels" do
    episode_started = ~U[2026-06-19 00:00:00Z]
    episode_peak = ~U[2026-06-19 00:04:00Z]
    finding_emitted = ~U[2026-06-19 00:06:00Z]
    episode_cleared = ~U[2026-06-19 00:10:00Z]

    anomaly = %{
      "id" => "event-1",
      "finding_uid" => "finding-1",
      "finding_title" => "CPU saturation",
      "message" => "breach confirmed after 8/5 consecutive anomalous slots",
      "metric_class" => "cpu",
      "metric_name" => "cpu.usage_percent",
      "metric_value" => 97.5,
      "score" => 4.2,
      "severity" => "High",
      "status" => "anomaly_open",
      "time" => DateTime.to_iso8601(finding_emitted),
      "metadata" => %{
        "finding_info" => %{
          "dimensions" => %{
            "consecutive_anomalous" => 8,
            "episode_started_at_unix_nano" => DateTime.to_unix(episode_started, :nanosecond),
            "episode_peak_at_unix_nano" => DateTime.to_unix(episode_peak, :nanosecond),
            "episode_peak_value" => 97.5,
            "observed_at_unix_nano" => DateTime.to_unix(finding_emitted, :nanosecond),
            "episode_ended_at_unix_nano" => DateTime.to_unix(episode_cleared, :nanosecond),
            "signals" => [
              %{
                "name" => "rolling_baseline",
                "enabled" => true,
                "ready" => true,
                "breached" => true,
                "score" => 4.2,
                "threshold" => 3.0,
                "sample_count" => 300,
                "mean" => 12.0,
                "stddev" => 2.0,
                "reason" => "rolling_baseline z-score 4.200 breached 3.000"
              }
            ]
          }
        }
      }
    }

    overview = %{
      status: :ok,
      anomaly_rows: [anomaly],
      capacity_rows: [],
      anomaly_query: "in:events limit:20",
      capacity_query: "in:capacity_forecasts limit:12",
      anomaly_filter: %{field: "service_radar_device_uid", label: "device", value: "router-1"},
      capacity_filter: %{field: "resource_id", label: "device", value: "router-1"},
      anomaly_error: nil,
      capacity_error: nil,
      metric_statuses: []
    }

    html =
      render_component(&AnomalyCapacityComponents.anomaly_capacity_section/1,
        overview: overview,
        detail: %{kind: "anomaly", row: anomaly},
        timezone: "Etc/UTC"
      )

    assert html =~ "CPU saturation"
    assert html =~ "Finding UID"
    assert html =~ "finding-1"
    assert html =~ "cpu.usage_percent"
    assert html =~ "High"
    assert html =~ "value 97.50"
    assert html =~ "score 4.20"
    assert html =~ "Observed"

    document = LazyHTML.from_fragment(html)
    observed_time = LazyHTML.query(document, "#anomaly-capacity-detail-observed-time")

    assert LazyHTML.attribute(observed_time, "datetime") == ["2026-06-19T00:06:00Z"]
    assert LazyHTML.attribute(observed_time, "data-user-time-zone") == ["Etc/UTC"]
    assert html =~ "breach confirmed after 8/5 consecutive anomalous slots"
  end

  test "does not treat opaque series keys as anomaly values" do
    anomaly = %{
      "id" => "event-opaque",
      "finding_uid" => "finding-opaque",
      "finding_title" => "Opaque key anomaly",
      "message" => "breach confirmed after 5/5 consecutive anomalous slots",
      "metric_class" => "cpu",
      "metric_name" => "cpu.usage_percent",
      "series_key" => "partition:agent:cpu0",
      "severity" => "High",
      "status" => "anomaly_open",
      "time" => "2026-06-19T00:06:00Z"
    }

    overview = %{
      status: :ok,
      anomaly_rows: [anomaly],
      capacity_rows: [],
      anomaly_query: "in:events limit:20",
      capacity_query: "in:capacity_forecasts limit:12",
      anomaly_filter: %{field: "service_radar_device_uid", label: "device", value: "router-1"},
      capacity_filter: %{field: "resource_id", label: "device", value: "router-1"},
      anomaly_error: nil,
      capacity_error: nil,
      metric_statuses: []
    }

    html =
      render_component(&AnomalyCapacityComponents.anomaly_capacity_section/1,
        overview: overview,
        detail: %{kind: "anomaly", row: anomaly},
        timezone: "Etc/UTC"
      )

    assert html =~ "partition:agent:cpu0"
    refute html =~ "value partition:agent:cpu0"
  end

  test "each recovery reading appears once with the comparison that was actually available" do
    checks = [
      %{"name" => "rolling", "ready" => true, "mean" => 88.0, "breached" => false},
      %{"name" => "seasonal", "enabled" => true, "ready" => false}
    ]

    row = %{
      "episode_uid" => "fixture",
      "time" => "2025-04-01T11:00:00Z",
      "status" => "cleared",
      "metric_name" => "ifOutUcastPkts",
      "detector" => "spike",
      "signals" => checks,
      "resolution_reason" => "recovered",
      "episode_peak_value" => 720.0,
      "sample_value" => 91.0
    }

    events =
      for {at, sample} <- [{~N[2025-04-01 10:57:00], 85.0}, {~N[2025-04-01 11:00:00], 91.0}] do
        %{
          transition: "clear",
          reason: "recovered",
          observed_at: at,
          evidence: %{"signals" => checks, "sample_value" => sample}
        }
      end

    html =
      render_component(&AnomalyCapacityComponents.anomaly_capacity_section/1,
        overview: AnomalyCapacityData.empty(),
        detail: %{kind: "anomaly", row: row, transitions: events},
        timezone: "Etc/UTC"
      )

    assert html =~ "peaked at 720.00 packets/s"
    assert length(String.split(html, "Measured 91.00 packets/s")) == 2
    assert html =~ "Measured 85.00 packets/s"
    assert html =~ "No reopening was recorded"
    doc = LazyHTML.from_fragment(html)
    assert LazyHTML.text(LazyHTML.query(doc, "details:not([open]) > summary")) =~ "Episode history"
    assert LazyHTML.text(LazyHTML.query(doc, "details")) =~ "Measured 85.00 packets/s"
    assert html =~ "Recent average (rolling)"
    assert html =~ "Same hour in previous weeks (seasonal)"
    assert html =~ "No comparison available"
  end

  test "shows suppression at recovery separately from the original trigger" do
    evidence = %{
      "name" => "seasonal",
      "ready" => true,
      "score" => 4.5,
      "threshold" => 2.5,
      "mean" => 800,
      "breached" => false,
      "reason" => "within recent burst envelope"
    }

    row = %{
      "episode_uid" => "example-episode",
      "status" => "cleared",
      "state" => "cleared",
      "metric_name" => "ifInOctets",
      "metric_class" => "snmp",
      "detector" => "spike",
      "resolution_reason" => "recovered",
      "opening_reason" => "Four elevated readings",
      "signals" => [evidence]
    }

    detail = %{
      kind: "anomaly",
      row: row,
      transitions: [
        %{
          transition: "open",
          reason: "Four elevated readings",
          observed_at: ~N[2025-01-01 03:00:00],
          evidence: %{"signals" => [%{evidence | "breached" => true}]}
        },
        %{
          transition: "clear",
          reason: "recovered",
          observed_at: ~N[2025-01-01 04:00:00],
          evidence: %{"signals" => [evidence]}
        }
      ]
    }

    html =
      render_component(&AnomalyCapacityComponents.anomaly_capacity_section/1,
        overview: AnomalyCapacityData.empty(),
        detail: detail,
        timezone: "Etc/UTC"
      )

    assert html =~ "Four elevated readings"
    assert html =~ "similar bursts occurred recently"
    assert html =~ "800.00 B/s"
    assert html =~ "4.50σ"
    assert html |> LazyHTML.from_fragment() |> LazyHTML.query("details") |> LazyHTML.text() =~ "4.50σ"
    refute html =~ "width: 90.909"
    assert html =~ "2.50σ"
    assert html =~ "Episode history"
    assert html =~ "episode-transition-1"
    assert html =~ "/observability/anomalies?q=in%3Aanomaly_transitions"
    refute html =~ "returned to its expected range"
    refute html =~ "Projected crossing"
  end

  test "explains a cleared flap-merged episode without presenting the opening breach as active" do
    anomaly = %{
      "id" => "episode-cleared-1",
      "finding_uid" => "finding-cleared-1",
      "finding_title" => "breach confirmed after 5/5 consecutive anomalous slots",
      "metric_class" => "interface",
      "metric_name" => "ifOutUcastPkts",
      "severity" => "High",
      "status" => "cleared",
      "state" => "cleared",
      "opening_reason" => "breach confirmed after 5/5 consecutive anomalous slots",
      "resolution_reason" => "anomaly cleared: flap merged",
      "reason" => "anomaly cleared: flap merged",
      "message" => "anomaly cleared: flap merged",
      "time" => "2026-07-18T08:36:00Z",
      "window_ended_at" => "2026-07-18T08:36:00Z"
    }

    overview = %{
      status: :ok,
      anomaly_rows: [anomaly],
      capacity_rows: [],
      anomaly_query: "in:events limit:20",
      capacity_query: "in:capacity_forecasts limit:12",
      anomaly_filter: %{field: "service_radar_device_uid", label: "device", value: "router-1"},
      capacity_filter: %{field: "resource_id", label: "device", value: "router-1"},
      anomaly_error: nil,
      capacity_error: nil,
      metric_statuses: []
    }

    html =
      render_component(&AnomalyCapacityComponents.anomaly_capacity_section/1,
        overview: overview,
        detail: %{kind: "anomaly", row: anomaly},
        timezone: "Etc/UTC"
      )

    assert html =~ "Resolved: outbound unicast packets per second"
    assert html =~ "This episode is now resolved."
    assert html =~ "grouped both occurrences into one incident"
    assert html =~ "Why it opened"
    assert html =~ "5 readings in a row were outside the expected range."
    assert html =~ "How anomaly episode lifecycle works"
    assert html =~ "anomaly-detection#episode-lifecycle"
  end

  test "a timeout separates the last alert report from closure and never claims recovery" do
    row = %{
      "episode_uid" => "example-timeout",
      "status" => "stale_closed",
      "state" => "cleared",
      "metric_name" => "ifInOctets",
      "resolution_reason" => "stale",
      "time" => "2025-05-03T11:45:00Z",
      "window_ended_at" => "2025-05-03T13:02:00Z",
      "sample_value" => 850,
      "signals" => [%{"name" => "trend", "enabled" => false}]
    }

    html =
      render_component(&AnomalyCapacityComponents.anomaly_capacity_detail_modal/1,
        detail: %{kind: "anomaly", row: row, transitions: []},
        timezone: "Etc/UTC"
      )

    assert html =~ "Recovery unconfirmed"
    assert html =~ "Timed out · inbound traffic"
    assert html =~ "Last alert report"
    assert html =~ "Closed automatically"
    assert html =~ ~r/id="anomaly-capacity-detail-observed-time"[^>]*datetime="2025-05-03T11:45:00Z"/
    assert html =~ ~r/id="anomaly-capacity-detail-timeout"[^>]*datetime="2025-05-03T13:02:00Z"/
    refute html =~ "hero-check-circle"
    refute html =~ "No comparison available"
  end

  test "renders bounded percent forecast values with current headroom" do
    capacity = %{
      "resource_label" => "Filesystem /",
      "resource_key" => "disk:/",
      "resource_id" => "router-1",
      "metric_name" => "disk.used_percent",
      "metric_class" => "disk",
      "value_unit" => "percent",
      "status" => "projected",
      "current_value" => 7.04,
      "projected_value" => 163.46,
      "projected_exhaustion_at" => "2026-08-01T07:00:00Z",
      "exhaustion_threshold" => 100.0,
      "confidence" => 0.994
    }

    overview = %{
      status: :ok,
      anomaly_rows: [],
      capacity_rows: [capacity],
      anomaly_query: "in:events limit:20",
      capacity_query: "in:capacity_forecasts limit:12",
      anomaly_filter: %{field: "service_radar_device_uid", label: "device", value: "router-1"},
      capacity_filter: %{field: "resource_id", label: "device", value: "router-1"},
      anomaly_error: nil,
      capacity_error: nil,
      metric_statuses: []
    }

    html =
      render_component(&AnomalyCapacityComponents.anomaly_capacity_section/1,
        overview: overview,
        detail: %{kind: "capacity", row: capacity},
        timezone: "Etc/UTC"
      )

    assert html =~ "projected 163.46%"
    assert html =~ "headroom 92.96%"
    refute html =~ "current remaining"
    refute html =~ "over threshold 63.46%"
  end

  test "renders selected finding metric context with the full detail focus window" do
    capacity = %{
      "finding_title" => "Capacity forecast: memory",
      "metric_class" => "memory",
      "metric_name" => "usage_percent memory_usage",
      "severity" => "Low",
      "status" => "inactive",
      "time" => "2026-06-22T16:00:00Z"
    }

    overview = %{
      status: :ok,
      anomaly_rows: [capacity],
      capacity_rows: [],
      anomaly_query: "in:events limit:20",
      capacity_query: "in:capacity_forecasts limit:12",
      anomaly_filter: %{field: "service_radar_device_uid", label: "device", value: "router-1"},
      capacity_filter: %{field: "resource_id", label: "device", value: "router-1"},
      anomaly_error: nil,
      capacity_error: nil,
      metric_statuses: []
    }

    points =
      for hour <- 14..18 do
        {DateTime.shift(~U[2026-06-22 00:00:00Z], hour: hour), hour * 1.0}
      end

    metric_sections = [
      %{
        key: "memory",
        title: "Memory",
        subtitle: "around Jun 22 16:00 UTC",
        error: nil,
        panels: [
          %{
            plugin: Timeseries,
            id: "memory-context",
            assigns: %{
              chart_mode: :single,
              rate_mode: :none,
              series_points: [{"usage_percent memory_usage", points}]
            }
          }
        ]
      }
    ]

    html =
      render_component(&AnomalyCapacityComponents.anomaly_capacity_section/1,
        overview: overview,
        detail: %{kind: "capacity", row: capacity},
        metric_sections: metric_sections,
        timezone: "Etc/UTC"
      )

    document = LazyHTML.from_fragment(html)

    assert html =~ "Measurements over time"

    panel_selector = "#panel-anomaly-capacity-detail-memory-memory-context-0"

    assert LazyHTML.attribute(
             LazyHTML.query(document, panel_selector),
             "data-timezone"
           ) == ["Etc/UTC"]

    assert LazyHTML.attribute(
             LazyHTML.query(document, "#{panel_selector} [data-time-axis-iso]"),
             "data-time-axis-iso"
           ) == [
             "2026-06-22T14:00:00Z",
             "2026-06-22T16:00:00Z",
             "2026-06-22T18:00:00Z"
           ]
  end

  test "seasonal detail shows the scored hour and hourly mean separately from evaluation time" do
    anomaly = %{
      "finding_uid" => "finding-seasonal-example",
      "finding_title" => "Seasonal CPU anomaly",
      "metric_class" => "cpu",
      "metric_name" => "usage_percent",
      "source_device_uid" => "host01.example.com",
      "severity" => "Low",
      "state" => "confirmed",
      "score" => 4.5,
      "time" => "2026-01-08T10:20:00Z",
      "metric_context_time" => "2026-01-08T09:30:00Z",
      "seasonal_disposition" => %{
        "sample_value" => 8.25,
        "bucket_started_at" => "2026-01-08T09:00:00Z",
        "bucket_ended_at" => "2026-01-08T10:00:00Z"
      }
    }

    overview = %{
      status: :ok,
      anomaly_rows: [anomaly],
      capacity_rows: [],
      anomaly_query: nil,
      capacity_query: nil,
      anomaly_filter: nil,
      capacity_filter: nil,
      anomaly_error: nil,
      capacity_error: nil,
      metric_statuses: []
    }

    points = for minute <- 0..360//30, do: {DateTime.shift(~U[2026-01-08 07:00:00Z], minute: minute), 8.0}

    sections = [
      %{
        key: "cpu",
        title: "CPU",
        subtitle: "selected finding window",
        panels: [
          %{
            plugin: Timeseries,
            id: "seasonal-cpu",
            assigns: %{chart_mode: :single, rate_mode: :none, series_points: [{"Overall utilization", points}]}
          },
          %{
            plugin: Timeseries,
            id: "seasonal-cores",
            assigns: %{chart_mode: :single, rate_mode: :none, series_points: [{"0", points}]}
          }
        ]
      }
    ]

    html =
      render_component(&AnomalyCapacityComponents.anomaly_capacity_section/1,
        overview: overview,
        detail: %{kind: "anomaly", row: anomaly},
        metric_sections: sections,
        timezone: "Etc/UTC"
      )

    document = LazyHTML.from_fragment(html)
    modal = LazyHTML.query(document, "#anomaly-capacity-detail-modal")
    assert LazyHTML.text(modal) =~ "hourly average of 8.25%"
    assert LazyHTML.text(modal) =~ "host01.example.com"
    assert LazyHTML.text(modal) =~ "Evaluated"
    assert LazyHTML.text(modal) =~ "this hour in previous weeks"

    for {id, timestamp} <- [
          {"observed-time", "2026-01-08T10:20:00Z"},
          {"bucket-start", "2026-01-08T09:00:00Z"},
          {"bucket-end", "2026-01-08T10:00:00Z"}
        ] do
      time = LazyHTML.query(modal, "#anomaly-capacity-detail-#{id}")
      assert LazyHTML.attribute(time, "datetime") == [timestamp]
    end

    panel = LazyHTML.query(modal, "#panel-anomaly-capacity-detail-cpu-seasonal-cpu-0")
    assert modal |> LazyHTML.query("#panel-anomaly-capacity-detail-cpu-seasonal-cores-1") |> Enum.empty?()
    band = LazyHTML.query(panel, "[data-testid=timeseries-anomaly-window]")
    assert LazyHTML.attribute(band, "data-overlay-label") == ["Scored hourly bucket"]
    marker = LazyHTML.query(panel, "[data-testid=timeseries-overlay-value]")
    assert LazyHTML.attribute(marker, "data-time-title-iso") == ["2026-01-08T09:30:00Z"]

    assert LazyHTML.attribute(LazyHTML.query(panel, "[data-time-axis-iso]"), "data-time-axis-iso") == [
             "2026-01-08T07:30:00Z",
             "2026-01-08T09:30:00Z",
             "2026-01-08T11:30:00Z"
           ]
  end

  test "draws the drift episode window and the baseline it departed from for a drift finding" do
    episode_started_at = ~U[2026-06-22 13:30:00Z]

    anomaly = %{
      "id" => "event-drift",
      "finding_uid" => "finding-drift",
      "finding_title" => "snmp sustained drift on switch-1",
      "metric_class" => "snmp",
      "metric_name" => "ifInUcastPkts",
      "if_index" => 23,
      "severity" => "Medium",
      "status" => "anomaly_update",
      "time" => "2026-06-22T16:00:00Z",
      "metadata" => %{
        "anomaly" => %{
          "detector_method" => "cusum_drift",
          "drift_direction" => "upward",
          "drift_target" => 120.0,
          "drift_scale" => 15.0,
          "drift_shift_sigma" => 2.0,
          "episode_started_at_unix_nano" => DateTime.to_unix(episode_started_at, :nanosecond),
          "reason" => "sustained upward drift"
        }
      }
    }

    overview = %{
      status: :ok,
      anomaly_rows: [anomaly],
      capacity_rows: [],
      anomaly_query: "in:events limit:20",
      capacity_query: "in:capacity_forecasts limit:12",
      anomaly_filter: %{field: "service_radar_device_uid", label: "device", value: "switch-1"},
      capacity_filter: %{field: "resource_id", label: "device", value: "switch-1"},
      anomaly_error: nil,
      capacity_error: nil,
      metric_statuses: []
    }

    # The chart holds two hours on each side of the finding, from 14:00 to 18:00.
    points =
      for minute <- 0..(6 * 60)//10 do
        {DateTime.shift(~U[2026-06-22 10:30:00Z], minute: minute), 120.0 + rem(minute, 7)}
      end

    metric_sections = [
      %{
        key: "interfaces",
        title: "Interface metrics",
        subtitle: "selected finding window",
        error: nil,
        panels: [
          %{
            plugin: Timeseries,
            id: "if-23",
            assigns: %{
              chart_mode: :single,
              rate_mode: :none,
              series_points: [{"ifInUcastPkts", points}]
            }
          }
        ]
      }
    ]

    html =
      render_component(&AnomalyCapacityComponents.anomaly_capacity_section/1,
        overview: overview,
        detail: %{kind: "anomaly", row: anomaly},
        metric_sections: metric_sections,
        timezone: "Etc/UTC"
      )

    document = LazyHTML.from_fragment(html)
    panel_selector = "#panel-anomaly-capacity-detail-interfaces-if-23-0"

    assert LazyHTML.attribute(
             LazyHTML.query(document, "#{panel_selector} [data-testid=timeseries-reference-line]"),
             "data-reference-label"
           ) == ["Drift baseline (120)", "Sustained level (+2.0 sigma, 150)"]

    assert LazyHTML.attribute(
             LazyHTML.query(document, "#{panel_selector} [data-testid=timeseries-anomaly-window]"),
             "data-overlay-label"
           ) == ["Drift episode"]

    assert html =~ "Shading marks the time the change lasted"

    # The episode opened at 13:30, before the chart: it fills the chart from its left edge.
    assert drift_episode_span(document, panel_selector) == {0.0, 0.5}

    assert LazyHTML.attribute(
             LazyHTML.query(document, "#{panel_selector} [data-time-axis-iso]"),
             "data-time-axis-iso"
           ) == ["2026-06-22T14:00:00Z", "2026-06-22T16:00:00Z", "2026-06-22T18:00:00Z"]

    recent =
      put_in(
        anomaly,
        ["metadata", "anomaly", "episode_started_at_unix_nano"],
        DateTime.to_unix(~U[2026-06-22 15:00:00Z], :nanosecond)
      )

    recent_html =
      render_component(&AnomalyCapacityComponents.anomaly_capacity_section/1,
        overview: overview,
        detail: %{kind: "anomaly", row: recent},
        metric_sections: metric_sections,
        timezone: "Etc/UTC"
      )

    assert recent_html |> LazyHTML.from_fragment() |> drift_episode_span(panel_selector) == {0.25, 0.5}

    legacy =
      Map.merge(anomaly, %{
        "episode_uid" => "sample",
        "status" => "open",
        "last_transition" => "update",
        "detector" => "drift"
      })

    legacy_html =
      render_component(&AnomalyCapacityComponents.anomaly_capacity_section/1,
        overview: overview,
        detail: %{kind: "anomaly", row: legacy, transitions: []},
        metric_sections: metric_sections,
        timezone: "Etc/UTC"
      )

    assert legacy_html =~ "No alert history is available"
    assert legacy_html =~ ~s(data-marker-label="Last alert update")
    refute legacy_html =~ "View reports"
    refute legacy_html =~ "timeseries-reference-line"
  end

  # The add-on reports the sustained level it measured, in metric units. The
  # sigma reconstruction (target + shift * scale) is only a fallback for older
  # verdicts: the anchor scale is refreshed every sample while the center stays
  # frozen, so the product can overstate the level badly.
  test "draws the emitted drift level rather than reconstructing it from sigma" do
    episode_started_at = ~U[2026-06-22 13:30:00Z]

    anomaly = %{
      "id" => "event-drift-level",
      "finding_uid" => "finding-drift-level",
      "finding_title" => "snmp sustained drift on switch-1",
      "metric_class" => "snmp",
      "metric_name" => "ifInUcastPkts",
      "if_index" => 23,
      "severity" => "Medium",
      "status" => "open",
      "time" => "2026-06-22T16:00:00Z",
      "unmapped" => %{
        "anomaly" => %{
          "detector_method" => "cusum_drift",
          "drift_direction" => "upward",
          "drift_target" => 120.0,
          "drift_scale" => 15.0,
          "drift_shift_sigma" => 2.0,
          "drift_level" => 140.0,
          "episode_started_at_unix_nano" => DateTime.to_unix(episode_started_at, :nanosecond)
        }
      }
    }

    overview = %{
      status: :ok,
      anomaly_rows: [anomaly],
      capacity_rows: [],
      anomaly_query: "in:events limit:20",
      capacity_query: "in:capacity_forecasts limit:12",
      anomaly_filter: %{field: "service_radar_device_uid", label: "device", value: "switch-1"},
      capacity_filter: %{field: "resource_id", label: "device", value: "switch-1"},
      anomaly_error: nil,
      capacity_error: nil,
      metric_statuses: []
    }

    points =
      for minute <- 0..(6 * 60)//10 do
        {DateTime.shift(~U[2026-06-22 10:30:00Z], minute: minute), 120.0 + rem(minute, 7)}
      end

    metric_sections = [
      %{
        key: "interfaces",
        title: "Interface metrics",
        subtitle: "selected finding window",
        error: nil,
        panels: [
          %{
            plugin: Timeseries,
            id: "if-23",
            assigns: %{
              chart_mode: :single,
              rate_mode: :none,
              series_points: [{"ifInUcastPkts", points}]
            }
          }
        ]
      }
    ]

    html =
      render_component(&AnomalyCapacityComponents.anomaly_capacity_section/1,
        overview: overview,
        detail: %{kind: "anomaly", row: anomaly},
        metric_sections: metric_sections,
        timezone: "Etc/UTC"
      )

    document = LazyHTML.from_fragment(html)
    panel_selector = "#panel-anomaly-capacity-detail-interfaces-if-23-0"

    assert LazyHTML.attribute(
             LazyHTML.query(document, "#{panel_selector} [data-testid=timeseries-reference-line]"),
             "data-reference-label"
           ) == ["Drift baseline (120)", "Sustained level (+2.0 sigma, 140)"]
  end

  # Rows read back from the events entity keep the verdict payload under
  # `unmapped.anomaly`, and add-ons before 0.3.8 published no drift target: the
  # baseline then comes from the seasonal signal when it was ready, else rolling.
  test "draws the drift band for a live event row whose payload sits under unmapped" do
    episode_started_at = ~U[2026-06-22 13:30:00Z]

    anomaly = %{
      "id" => "event-drift-live",
      "finding_uid" => "finding-drift-live",
      "finding_title" => "snmp sustained drift on switch-1",
      "metric_class" => "snmp",
      "metric_name" => "ifInUcastPkts",
      "if_index" => 23,
      "severity" => "Medium",
      "status" => "open",
      "time" => "2026-06-22T16:00:00Z",
      "unmapped" => %{
        "detector_method" => "cusum_drift",
        "anomaly" => %{
          "detector_method" => "cusum_drift",
          "drift_direction" => "upward",
          "episode_started_at_unix_nano" => DateTime.to_unix(episode_started_at, :nanosecond),
          "reason" => "sustained upward drift",
          "signals" => [
            %{"name" => "rolling", "ready" => true, "mean" => 120.0, "stddev" => 15.0},
            %{"name" => "seasonal", "ready" => true, "mean" => 130.0, "stddev" => 9.0}
          ]
        }
      }
    }

    overview = %{
      status: :ok,
      anomaly_rows: [anomaly],
      capacity_rows: [],
      anomaly_query: "in:events limit:20",
      capacity_query: "in:capacity_forecasts limit:12",
      anomaly_filter: %{field: "service_radar_device_uid", label: "device", value: "switch-1"},
      capacity_filter: %{field: "resource_id", label: "device", value: "switch-1"},
      anomaly_error: nil,
      capacity_error: nil,
      metric_statuses: []
    }

    points =
      for minute <- 0..(6 * 60)//10 do
        {DateTime.shift(~U[2026-06-22 10:30:00Z], minute: minute), 120.0 + rem(minute, 7)}
      end

    metric_sections = [
      %{
        key: "interfaces",
        title: "Interface metrics",
        subtitle: "selected finding window",
        error: nil,
        panels: [
          %{
            plugin: Timeseries,
            id: "if-23",
            assigns: %{
              chart_mode: :single,
              rate_mode: :none,
              series_points: [{"ifInUcastPkts", points}]
            }
          }
        ]
      }
    ]

    html =
      render_component(&AnomalyCapacityComponents.anomaly_capacity_section/1,
        overview: overview,
        detail: %{kind: "anomaly", row: anomaly},
        metric_sections: metric_sections,
        timezone: "Etc/UTC"
      )

    document = LazyHTML.from_fragment(html)
    panel_selector = "#panel-anomaly-capacity-detail-interfaces-if-23-0"

    assert LazyHTML.attribute(
             LazyHTML.query(document, "#{panel_selector} [data-testid=timeseries-reference-line]"),
             "data-reference-label"
           ) == ["Drift baseline (130)"]

    assert LazyHTML.attribute(
             LazyHTML.query(document, "#{panel_selector} [data-testid=timeseries-anomaly-window]"),
             "data-overlay-label"
           ) == ["Drift episode"]

    assert html =~ "Shading marks the time the change lasted"
  end

  test "renders an explicit note when the detail marker is outside the metric context window" do
    capacity = %{
      "finding_title" => "Capacity forecast: memory",
      "metric_class" => "memory",
      "metric_name" => "usage_percent memory_usage",
      "severity" => "Low",
      "status" => "projected",
      "forecasted_at" => "2026-06-22T21:00:00Z",
      "projected_exhaustion_at" => "2026-06-29T20:00:00Z"
    }

    overview = %{
      status: :ok,
      anomaly_rows: [],
      capacity_rows: [capacity],
      anomaly_query: "in:events limit:20",
      capacity_query: "in:capacity_forecasts limit:12",
      anomaly_filter: %{field: "service_radar_device_uid", label: "device", value: "router-1"},
      capacity_filter: %{field: "resource_id", label: "device", value: "router-1"},
      anomaly_error: nil,
      capacity_error: nil,
      metric_statuses: []
    }

    # The last sample is three hours before the marker, so the two hours around it are empty.
    points =
      for hour <- 14..18 do
        {DateTime.shift(~U[2026-06-22 00:00:00Z], hour: hour), hour * 1.0}
      end

    metric_sections = [
      %{
        key: "memory",
        title: "Memory",
        subtitle: "around Jun 22 21:00 UTC",
        error: nil,
        panels: [
          %{
            plugin: Timeseries,
            id: "memory-context",
            assigns: %{
              chart_mode: :single,
              rate_mode: :none,
              series_points: [{"usage_percent memory_usage", points}]
            }
          }
        ]
      }
    ]

    html =
      render_component(&AnomalyCapacityComponents.anomaly_capacity_section/1,
        overview: overview,
        detail: %{kind: "capacity", row: capacity},
        metric_sections: metric_sections,
        timezone: "Etc/UTC"
      )

    assert html =~ "data-annotation-window-position=\"after_window\""
    assert html =~ "data-testid=\"timeseries-marker-window-note\""
    assert html =~ "Capacity forecast is after this chart window"
  end

  test "sorts recent anomaly findings newest-first regardless of finding state" do
    rows = [
      confirmed_finding("Confirmed medium finding", "Medium", "2026-09-09T00:21:00Z"),
      cleared_finding("Older cleared low finding", "Low", "2026-09-09T00:19:00Z"),
      cleared_finding("Newest cleared low finding", "Low", "2026-09-09T00:24:00Z")
    ]

    html = render_findings(rows, %{"severity" => "all", "status" => "all", "sort" => "newest"})

    assert_finding_order(html, [
      "Newest cleared low finding",
      "Confirmed medium finding",
      "Older cleared low finding"
    ])
  end

  test "sorts recent anomaly findings oldest-first regardless of finding state" do
    rows = [
      confirmed_finding("Confirmed medium finding", "Medium", "2026-09-09T00:21:00Z"),
      cleared_finding("Older cleared low finding", "Low", "2026-09-09T00:19:00Z"),
      cleared_finding("Newest cleared low finding", "Low", "2026-09-09T00:24:00Z")
    ]

    html = render_findings(rows, %{"severity" => "all", "status" => "all", "sort" => "oldest"})

    assert_finding_order(html, [
      "Older cleared low finding",
      "Confirmed medium finding",
      "Newest cleared low finding"
    ])
  end

  test "sorts recent anomaly findings by severity before recency" do
    rows = [
      cleared_finding("Older cleared low finding", "Low", "2026-09-09T00:19:00Z"),
      cleared_finding("Newest cleared low finding", "Low", "2026-09-09T00:24:00Z"),
      confirmed_finding("Confirmed medium finding", "Medium", "2026-09-09T00:21:00Z"),
      cleared_finding("Old cleared high finding", "High", "2026-09-08T23:58:00Z")
    ]

    html = render_findings(rows, %{"severity" => "all", "status" => "all", "sort" => "severity"})

    assert_finding_order(html, [
      "Old cleared high finding",
      "Confirmed medium finding",
      "Newest cleared low finding",
      "Older cleared low finding"
    ])
  end

  test "renders loading skeleton and spinner when loading is true" do
    html =
      render_component(&AnomalyCapacityComponents.anomaly_capacity_section/1,
        loading: true,
        timezone: "Etc/UTC"
      )

    assert html =~ "sr-ui-spinner"
    assert html =~ ~s(aria-busy="true")
    assert html =~ ~s(aria-live="polite")
    assert html =~ "Loading anomaly and capacity data..."
    assert html =~ "anomaly-capacity-skeleton"
    assert html =~ "Anomaly &amp; Capacity"
    refute html =~ "Recent Anomaly Findings"
    refute html =~ "Capacity Runway"
    refute html =~ "Open findings"
  end

  test "same-device refresh keeps the current finding and controls visible" do
    row = confirmed_finding("Inbound traffic changed", "Medium", "2025-03-04T10:00:00Z")
    overview = %{AnomalyCapacityData.empty() | anomaly_rows: [row], anomaly_query: "in:events"}

    html =
      render_component(&AnomalyCapacityComponents.anomaly_capacity_section/1,
        loading: true,
        load_mode: :refresh,
        overview: overview,
        timezone: "Etc/UTC"
      )

    assert html =~ "Inbound traffic changed"
    assert html =~ "Open findings"
    assert html =~ "Capacity Runway"
    refute html =~ "anomaly-capacity-skeleton"
  end

  test "renders loaded content and hides skeleton when loading is false" do
    overview = %{
      status: :ok,
      anomaly_rows: [],
      capacity_rows: [],
      anomaly_query: nil,
      capacity_query: nil,
      anomaly_filter: nil,
      capacity_filter: nil,
      anomaly_error: nil,
      capacity_error: nil,
      metric_statuses: []
    }

    html =
      render_component(&AnomalyCapacityComponents.anomaly_capacity_section/1,
        loading: false,
        overview: overview,
        timezone: "Etc/UTC"
      )

    refute html =~ "sr-ui-spinner"
    refute html =~ ~s(aria-busy="true")
    refute html =~ "anomaly-capacity-skeleton"
    assert html =~ "Recent Anomaly Findings"
    assert html =~ "Capacity Runway"
  end

  defp render_findings(rows, filters) do
    overview = %{
      status: :ok,
      anomaly_rows: rows,
      capacity_rows: [],
      anomaly_query: "in:events limit:20",
      capacity_query: "in:capacity_forecasts limit:12",
      anomaly_filter: %{field: "service_radar_device_uid", label: "device", value: "router-1"},
      capacity_filter: %{field: "resource_id", label: "device", value: "router-1"},
      anomaly_error: nil,
      capacity_error: nil,
      metric_statuses: []
    }

    render_component(&AnomalyCapacityComponents.anomaly_capacity_section/1,
      overview: overview,
      anomaly_filters: filters,
      timezone: "Etc/UTC"
    )
  end

  defp confirmed_finding(title, severity, time) do
    %{
      "finding_title" => title,
      "metric_name" => "ifInUcastPkts",
      "if_index" => 30,
      "score" => 4.98,
      "severity" => severity,
      "status" => "anomaly_open",
      "state" => "confirmed",
      "time" => time
    }
  end

  defp cleared_finding(title, severity, time) do
    %{
      "finding_title" => title,
      "episode_uid" => "episode-#{Base.encode16(title, case: :lower)}",
      "metric_name" => "ifOutUcastPkts",
      "if_index" => 3,
      "score" => 3.22,
      "severity" => severity,
      "status" => "cleared",
      "state" => "cleared",
      "time" => time
    }
  end

  defp assert_finding_order(html, titles) do
    positions =
      Enum.map(titles, fn title ->
        case :binary.match(html, title) do
          {position, _} -> position
          :nomatch -> flunk("expected finding #{inspect(title)} in rendered findings")
        end
      end)

    assert positions == Enum.sort(positions),
           "expected findings in order #{inspect(titles)}"
  end

  defp series_component(name, value), do: "#{name}=#{series_hex(value)}"
  defp series_tag_component(name, value), do: "tag_#{series_hex(name)}=#{series_hex(value)}"
  defp series_hex(value), do: value |> to_string() |> Base.encode16(case: :lower)

  # Start and end of the shaded episode as fractions of the time axis.
  defp drift_episode_span(document, panel_selector) do
    number = fn selector, name ->
      [value | _] = document |> LazyHTML.query("#{panel_selector} #{selector}") |> LazyHTML.attribute(name)
      {number, ""} = Float.parse(value)
      number
    end

    left = number.("[data-chart-width]", "data-chart-left-pad")
    right = number.("[data-chart-width]", "data-chart-width") - number.("[data-chart-width]", "data-chart-right-pad")
    start = number.("[data-testid=timeseries-anomaly-window]", "x")
    width = number.("[data-testid=timeseries-anomaly-window]", "width")

    {Float.round((start - left) / (right - left), 2), Float.round((start + width - left) / (right - left), 2)}
  end
end
