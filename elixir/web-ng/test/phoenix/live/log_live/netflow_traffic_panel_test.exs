defmodule ServiceRadarWebNGWeb.LogLive.NetflowTrafficPanelTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest
  import ServiceRadarWebNGWeb.LogLive.NetflowChartRangeSupport

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Components.ServicePicker
  alias ServiceRadarWebNGWeb.LogLive.Index, as: LogLiveIndex
  alias ServiceRadarWebNGWeb.LogLive.Index.TimeseriesChart
  alias ServiceRadarWebNGWeb.LogLive.Index.TrafficLabels

  @moduletag :db_free

  test "LogLive.Index renders imported traffic charts, activity cards, and summary formatters" do
    grid_doc =
      (&LogLiveIndex.render/1)
      |> render_component(
        log_live_netflows_assigns(%{
          netflow_view: "traffic",
          netflow_graph_mode: "grid",
          netflow_compare_mode: "previous",
          netflow_timeseries: %{bucket_seconds: 300, points: points()},
          netflow_timeseries_compare: %{bucket_seconds: 300, points: compare_points()},
          netflow_protocol_activity: protocol_activity(),
          netflow_app_activity: app_activity()
        })
      )
      |> LazyHTML.from_fragment()

    timeseries = LazyHTML.query(grid_doc, "#netflow-traffic-timeseries")
    assert one?(timeseries)
    assert one?(LazyHTML.query(timeseries, "polyline[stroke-dasharray='4 4']"))
    assert LazyHTML.text(timeseries) =~ "compare: previous"
    assert LazyHTML.text(timeseries) =~ "max: 1.5 KB"
    assert LazyHTML.text(grid_doc) =~ "bucket: 5m"
    assert one?(LazyHTML.query(grid_doc, "#netflow-protocol-stacked"))
    assert one?(LazyHTML.query(grid_doc, "#netflow-app-stacked"))

    stacked_doc =
      (&LogLiveIndex.render/1)
      |> render_component(
        log_live_netflows_assigns(%{
          netflow_view: "traffic",
          netflow_graph_mode: "stacked",
          netflow_timeseries: %{bucket_seconds: 300, points: points()},
          netflow_timeseries_stacked: %{
            bucket_seconds: 300,
            keys: ["web", "db"],
            points: stacked_points()
          },
          netflow_protocol_activity: protocol_activity(),
          netflow_app_activity: app_activity()
        })
      )
      |> LazyHTML.from_fragment()

    top_stacked = LazyHTML.query(stacked_doc, "#netflow-top-stacked")
    assert one?(top_stacked)
    assert LazyHTML.attribute(top_stacked, "data-range-event") == ["netflow_range_selected"]
    assert one?(LazyHTML.query(stacked_doc, "#netflow-protocol-stacked"))
    assert one?(LazyHTML.query(stacked_doc, "#netflow-app-stacked"))

    overview_doc =
      (&LogLiveIndex.render/1)
      |> render_component(
        log_live_netflows_assigns(%{
          netflow_view: "overview",
          netflow_graph_mode: "lines",
          netflow_timeseries: %{bucket_seconds: 3600, points: points()},
          netflow_summary: %{
            total: 42,
            tcp: 30,
            udp: 10,
            other: 2,
            total_bytes: 2_621_440,
            total_packets: 1200,
            avg_bps: 2_500_000.0,
            avg_pps: 12.5,
            window_seconds: 3600
          }
        })
      )
      |> LazyHTML.from_fragment()

    assert LazyHTML.text(overview_doc) =~ "2.5 MB"
    assert LazyHTML.text(overview_doc) =~ "2.5 Mbps"
    assert LazyHTML.text(overview_doc) =~ "bucket: 1h"
  end

  test "byte, rate, and bucket labels keep their existing text, including a zero-second bucket" do
    assert TrafficLabels.format_bucket(45) == "45s"
    assert TrafficLabels.format_bucket(90) == "90s"
    assert TrafficLabels.format_bucket(300) == "5m"
    assert TrafficLabels.format_bucket(3600) == "1h"

    assert TrafficLabels.format_netflow_bytes(nil) == "0 B"
    assert TrafficLabels.format_netflow_bytes(512) == "512 B"
    assert TrafficLabels.format_netflow_bytes("2048") == "2.0 KB"
    assert TrafficLabels.format_netflow_bytes(2_621_440) == "2.5 MB"
    assert TrafficLabels.format_netflow_bytes(2_147_483_648) == "2.0 GB"
    assert TrafficLabels.format_netflow_bytes("not-a-number") == "—"
    assert TrafficLabels.format_netflow_bytes(:invalid) == "—"

    assert TrafficLabels.format_netflow_bps(nil) == "0 bps"
    assert TrafficLabels.format_netflow_bps(500) == "500.0 bps"
    assert TrafficLabels.format_netflow_bps(1_500.0) == "1.5 Kbps"
    assert TrafficLabels.format_netflow_bps(2_500_000.0) == "2.5 Mbps"
    assert TrafficLabels.format_netflow_bps(1_500_000_000.0) == "1.5 Gbps"
    assert TrafficLabels.format_netflow_bps(-1.0) == "—"
    assert TrafficLabels.format_netflow_bps("invalid") == "—"

    zero_bucket_doc =
      (&TimeseriesChart.netflow_timeseries_chart/1)
      |> render_component(%{
        points: [
          %{bucket_start: ~U[2026-08-27 10:00:00Z], bucket_end: ~U[2026-08-27 10:05:00Z]},
          point(~U[2026-08-27 10:05:00Z], ~U[2026-08-27 10:10:00Z], 125)
        ],
        compare_points: [],
        bucket_seconds: 0,
        compare_mode: "off",
        mode: "lines",
        timezone: "Etc/UTC"
      })
      |> LazyHTML.from_fragment()

    selector = LazyHTML.query(zero_bucket_doc, "#netflow-traffic-timeseries")

    assert decode_attribute(selector, "data-points") == [
             %{
               "bucket_seconds" => 0,
               "bytes" => 0,
               "start" => "2026-08-27T10:00:00Z",
               "end" => "2026-08-27T10:04:59.999999Z"
             },
             %{
               "bucket_seconds" => 0,
               "bytes" => 125,
               "start" => "2026-08-27T10:05:00Z",
               "end" => "2026-08-27T10:09:59.999999Z"
             }
           ]

    assert LazyHTML.attribute(
             LazyHTML.query(selector, "title[data-netflow-time='range-title']"),
             "data-time-fallback"
           ) == [
             "window: 2026-08-27T10:00:00Z → 2026-08-27T10:04:59.999999Z\nbytes: 0 B\navg rate: 0.0 bps",
             "window: 2026-08-27T10:05:00Z → 2026-08-27T10:09:59.999999Z\nbytes: 125 B\navg rate: 1.0 Kbps"
           ]
  end

  defp compare_points do
    [
      point(~U[2026-08-27 09:00:00Z], ~U[2026-08-27 09:05:00Z], 512),
      point(~U[2026-08-27 09:05:00Z], ~U[2026-08-27 09:10:00Z], 1536),
      point(~U[2026-08-27 09:10:00Z], ~U[2026-08-27 09:15:00Z], 768)
    ]
  end

  defp log_live_netflows_assigns(overrides) do
    scope =
      Scope.for_user(%{
        id: "00000000-0000-0000-0000-000000000001",
        email: "operator@example.test",
        role: :admin,
        timezone: "America/Chicago"
      })

    Map.merge(
      %{
        flash: %{},
        current_scope: scope,
        active_tab: "netflows",
        alert_evaluation_mode: :active,
        tab_loading: false,
        logs: [],
        traces: [],
        metrics: [],
        events: [],
        alerts: [],
        netflows: [],
        alert_selection: MapSet.new(),
        alert_bulk_result: nil,
        alert_bulk_duration: "1h",
        can_manage_alerts?: false,
        alert_summary: %{
          total: 0,
          pending: 0,
          acknowledged: 0,
          resolved: 0,
          escalated: 0,
          suppressed: 0
        },
        summary: %{total: 0, fatal: 0, error: 0, warning: 0, info: 0, debug: 0},
        event_summary: %{total: 0, critical: 0, high: 0, medium: 0, low: 0, time: "last_24h"},
        netflow_summary: %{
          total: 3,
          tcp: 2,
          udp: 1,
          other: 0,
          total_bytes: 600,
          total_packets: 12,
          avg_bps: 1_200.0,
          avg_pps: 1.0,
          window_seconds: 3600
        },
        trace_stats: %{total: 0, error_traces: 0, slow_traces: 0},
        trace_latency: %{
          avg_duration_ms: 0.0,
          p95_duration_ms: 0.0,
          service_count: 0,
          sample_size: 0
        },
        metrics_stats: %{total: 0, slow: 0, error: 0, ok: 0},
        metrics_view: "samples",
        otlp_metric_names: [],
        otlp_selected_metric: nil,
        otlp_metric_series: [],
        logs_live?: false,
        netflows_live?: false,
        events_live?: false,
        traces_live?: false,
        metrics_live?: false,
        alerts_live?: false,
        logs_rollup_status: %{available?: true},
        trace_rollup_status: %{available?: true},
        service_stats_scope: nil,
        service_filter_notice?: false,
        service_filter_allowed?: false,
        service_picker: ServicePicker.initial_state(),
        selected_netflow: nil,
        netflow_context: %{},
        netflow_arin_lookup: %{},
        netflow_top_talkers: [],
        netflow_top_ports: [],
        netflow_timeseries: %{bucket_seconds: 300, points: []},
        netflow_timeseries_compare: %{bucket_seconds: 300, points: []},
        netflow_timeseries_stacked: %{bucket_seconds: 300, keys: [], points: []},
        netflow_protocol_activity: %{bucket_seconds: 300, keys: [], points: [], colors: %{}},
        netflow_app_activity: %{bucket_seconds: 300, keys: [], points: [], colors: %{}},
        netflow_frequent_talkers_packets: [],
        netflow_frequent_talkers_bytes: [],
        netflow_rdns_map: %{},
        netflow_threat_map: %{},
        netflow_compact?: false,
        netflow_talker_cidr: nil,
        netflow_compare_mode: "off",
        netflow_geo_side: "dst",
        netflow_geo_heatmap: [],
        netflow_sankey_prefix: 24,
        netflow_sankey: %{edges: [], sources: [], mids: [], dests: []},
        netflow_sankey_edges_json: "[]",
        netflow_stack_mode: "ports",
        netflow_graph_mode: "stacked",
        netflow_view: "traffic",
        limit: 50,
        pagination: %{},
        streams: %{logs: [], events: []},
        srql: %{
          enabled: true,
          page_path: "/observability/netflows",
          query: "in:flows time:last_1h sort:time:desc",
          pagination: %{}
        }
      },
      overrides
    )
  end
end
