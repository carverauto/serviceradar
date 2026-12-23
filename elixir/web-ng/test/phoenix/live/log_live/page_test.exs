defmodule ServiceRadarWebNGWeb.LogLive.PageTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Components.ServicePicker
  alias ServiceRadarWebNGWeb.LogLive.Index, as: LogLiveIndex
  alias ServiceRadarWebNGWeb.LogLive.Page

  @moduletag :db_free

  test "logs tab renders live header, rollup warning, service scope notice, rows, and pagination" do
    log_row = %{
      "id" => "00000000-0000-0000-0000-000000000101",
      "timestamp" => "2026-08-30T18:00:00Z",
      "severity_text" => "ERROR",
      "service_name" => "edge-api",
      "body" => "upstream timeout on synthetic request"
    }

    doc =
      render_index(%{
        active_tab: "logs",
        logs: [log_row],
        streams: %{logs: [{"log-1", log_row}], events: []},
        logs_live?: true,
        summary: %{total: 12, fatal: 1, error: 3, warning: 2, info: 5, debug: 1},
        logs_rollup_status: %{healthy?: false, messages: ["Rollup lagging.", "", nil]},
        service_filter_allowed?: true,
        service_filter_notice?: true,
        service_stats_scope: ["edge-api"],
        pagination_page: 2,
        srql: %{
          enabled: true,
          page_path: "/observability/logs",
          query: "in:logs service_name:edge-api time:last_24h sort:timestamp:desc",
          pagination: %{"prev_cursor" => "prev-tok", "next_cursor" => "next-tok"}
        }
      })

    text = LazyHTML.text(doc)

    assert Enum.count(LazyHTML.query(doc, "#service-filter-not-carried[role='status']")) == 1
    assert Enum.count(LazyHTML.query(doc, "#logs-rollup-warning[role='alert']")) == 1
    assert LazyHTML.text(LazyHTML.query(doc, "#logs-rollup-warning")) =~ "Rollup lagging."
    assert LazyHTML.text(LazyHTML.query(doc, "#service-stats-scope")) =~ "Cards scoped to edge-api"
    assert Enum.count(LazyHTML.query(doc, "#logs-level-summary")) == 1
    assert text =~ "Log Stream"
    assert text =~ "Streaming newest log updates."
    assert LazyHTML.text(LazyHTML.query(doc, "#logs")) =~ "upstream timeout on synthetic request"
    assert text =~ "Showing 1 result"
    assert Enum.count(LazyHTML.query(doc, "button[aria-label='First page']")) == 1

    paused_doc =
      render_index(%{
        active_tab: "logs",
        logs_live?: false,
        logs_rollup_status: %{healthy?: false},
        service_filter_allowed?: false,
        service_filter_notice?: true
      })

    paused_text = LazyHTML.text(paused_doc)
    assert paused_text =~ "Logs"
    assert paused_text =~ "Click any log entry to view full details."
    assert LazyHTML.text(LazyHTML.query(paused_doc, "#logs-rollup-warning")) =~ "unavailable or stale"
    assert Enum.empty?(LazyHTML.query(paused_doc, "#service-filter-not-carried"))
    assert Enum.empty?(LazyHTML.query(paused_doc, "#service-stats-scope"))
  end

  test "traces tab renders trace rollup warning, summary cards, rows, and live header toggle" do
    trace_row = %{
      "trace_id" => "0123456789abcdef0123456789abcdef",
      "timestamp" => "2026-08-30T18:01:00Z",
      "root_service_name" => "checkout-svc",
      "root_span_name" => "POST /orders",
      "duration_ms" => 145.5,
      "span_count" => 7,
      "error_count" => 1
    }

    doc =
      render_index(%{
        active_tab: "traces",
        traces: [trace_row],
        traces_live?: false,
        trace_cards_window: "last_24h",
        trace_stats: %{total: 20, error_traces: 2, slow_traces: 3},
        trace_latency: %{avg_duration_ms: 42.0, p95_duration_ms: 120.0, service_count: 2, sample_size: 20},
        trace_rollup_status: %{healthy?: false, messages: ["Trace rollup behind."]},
        srql: %{
          enabled: true,
          page_path: "/observability/traces",
          query: "in:otel_trace_summaries time:last_24h sort:timestamp:desc",
          pagination: %{}
        }
      })

    text = LazyHTML.text(doc)
    assert text =~ "Trace rollups need attention"
    assert text =~ "Trace rollup behind."
    assert Enum.count(LazyHTML.query(doc, "#traces-summary-cards")) == 1
    assert text =~ "Traces"
    assert text =~ "Click a trace to open the span waterfall."
    assert LazyHTML.text(LazyHTML.query(doc, "#traces")) =~ "POST /orders"
    assert text =~ "Showing 1 result"
    assert Enum.empty?(LazyHTML.query(doc, "#logs-rollup-warning"))

    live_doc =
      render_index(%{
        active_tab: "traces",
        traces_live?: true,
        trace_rollup_status: %{healthy?: false}
      })

    live_text = LazyHTML.text(live_doc)
    assert live_text =~ "Trace Stream"
    assert live_text =~ "Trace observability data may be stale."
  end

  test "metrics tab switches between samples with pagination and OTLP points without pagination" do
    metric_row = %{
      "timestamp" => "2026-08-30T18:02:00Z",
      "service_name" => "ingestor-svc",
      "metric_type" => "span",
      "span_name" => "db.query",
      "span_id" => "abcdef0123456789",
      "trace_id" => "0123456789abcdef0123456789abcdef",
      "duration_ms" => 55.2
    }

    samples_doc =
      render_index(%{
        active_tab: "metrics",
        metrics_view: "samples",
        metrics_live?: true,
        metrics: [metric_row],
        metrics_stats: %{total: 10, slow_spans: 1, error_spans: 0, error_rate: 0.0, avg_duration_ms: 12.5},
        srql: %{
          enabled: true,
          page_path: "/observability/metrics",
          query: "in:otel_metrics time:last_1h sort:timestamp:desc",
          pagination: %{}
        }
      })

    samples_text = LazyHTML.text(samples_doc)
    assert samples_text =~ "Metric Stream"
    assert LazyHTML.text(LazyHTML.query(samples_doc, "#metrics-pane-label-samples")) =~ "Span samples"
    assert LazyHTML.text(LazyHTML.query(samples_doc, "#metrics")) =~ "db.query"
    assert samples_text =~ "Showing 1 result"
    assert Enum.empty?(LazyHTML.query(samples_doc, "#metrics-pane-label-points"))

    points_doc =
      render_index(%{
        active_tab: "metrics",
        metrics_view: "points",
        metrics: [metric_row],
        otlp_metric_names: [%{name: "http.server.duration", type: "histogram", unit: "ms", points: 42}],
        otlp_selected_metric: "http.server.duration",
        srql: %{
          enabled: true,
          page_path: "/observability/metrics",
          query: "in:otel_metric_points time:last_1h sort:timestamp:desc",
          pagination: %{}
        }
      })

    points_text = LazyHTML.text(points_doc)
    assert LazyHTML.text(LazyHTML.query(points_doc, "#metrics-pane-label-points")) =~ "OTLP metrics"
    assert LazyHTML.text(LazyHTML.query(points_doc, "#otlp-metric-names")) =~ "http.server.duration"
    assert Enum.empty?(LazyHTML.query(points_doc, "#metrics-pane-label-samples"))
    refute points_text =~ "Showing 1 result"
  end

  test "events and alerts tabs gate service banners, evaluation warnings, and bulk selection" do
    event_row = %{
      "id" => "00000000-0000-0000-0000-000000000201",
      "time" => "2026-08-30T18:03:00Z",
      "severity" => "High",
      "source" => "edge-poller",
      "message" => "synthetic threshold breach"
    }

    events_doc =
      render_index(%{
        active_tab: "events",
        events: [event_row],
        streams: %{logs: [], events: [{"event-1", event_row}]},
        events_live?: true,
        event_summary: %{total: 5, critical: 1, high: 2, medium: 1, low: 1, time: "last_24h"},
        service_filter_allowed?: true,
        service_filter_notice?: true,
        service_stats_scope: ["edge-api"]
      })

    events_text = LazyHTML.text(events_doc)
    assert events_text =~ "Event Severity Breakdown"
    assert events_text =~ "Event Stream"
    assert LazyHTML.text(LazyHTML.query(events_doc, "#events")) =~ "synthetic threshold breach"
    assert events_text =~ "Showing 1 result"
    assert Enum.empty?(LazyHTML.query(events_doc, "#service-filter-not-carried"))
    assert Enum.empty?(LazyHTML.query(events_doc, "#service-stats-scope"))

    empty_camera_doc =
      render_index(%{
        active_tab: "events",
        events: [],
        streams: %{logs: [], events: []},
        events_live?: false,
        event_summary: %{total: 10, critical: 0, high: 0, medium: 0, low: 10, time: "last_7d"},
        srql: %{
          enabled: true,
          page_path: "/observability/events",
          query: "in:events log_provider:axis-camera",
          pagination: %{}
        }
      })

    assert LazyHTML.text(LazyHTML.query(empty_camera_doc, "#events-filter-camera")) =~ "Camera Events"
    assert LazyHTML.text(LazyHTML.query(empty_camera_doc, "#events-filter-axis-vapix")) =~ "Axis VAPIX"
    assert LazyHTML.text(LazyHTML.query(empty_camera_doc, "#events-filter-axis-mqtt")) =~ "Axis MQTT"

    assert [href_24h] =
             empty_camera_doc
             |> LazyHTML.query("#events-empty-expand-24h")
             |> LazyHTML.attribute("href")

    assert URI.decode_www_form(href_24h) =~ "in:events log_provider:axis-camera time:last_24h"

    assert [href_7d] =
             empty_camera_doc
             |> LazyHTML.query("#events-window-last_7d")
             |> LazyHTML.attribute("href")

    assert URI.decode_www_form(href_7d) =~ "in:events log_provider:axis-camera time:last_7d"

    alerts = [
      %{
        "id" => "00000000-0000-0000-0000-000000000301",
        "triggered_at" => "2026-08-30T18:04:00Z",
        "severity" => "critical",
        "status" => "pending",
        "title" => "Primary link down"
      },
      %{
        "id" => "00000000-0000-0000-0000-000000000302",
        "triggered_at" => "2026-08-30T18:05:00Z",
        "severity" => "warning",
        "status" => "acknowledged",
        "title" => "Packet loss elevated"
      }
    ]

    alerts_doc =
      render_index(%{
        active_tab: "alerts",
        alerts: alerts,
        alerts_live?: false,
        alert_evaluation_mode: :disabled,
        can_manage_alerts?: true,
        alert_selection: MapSet.new(["00000000-0000-0000-0000-000000000301"])
      })

    alerts_text = LazyHTML.text(alerts_doc)
    assert alerts_text =~ "Alert Status Overview"
    assert Enum.count(LazyHTML.query(alerts_doc, "[data-testid='alerts-evaluation-not-activated']")) == 1
    assert alerts_text =~ "mode: disabled"
    assert Enum.count(LazyHTML.query(alerts_doc, "a[href='/settings/rules?tab=alerts']")) == 1
    assert alerts_text =~ "1 of 2 selected"
    assert Enum.count(LazyHTML.query(alerts_doc, "#alerts-select-all")) == 1
    assert alerts_text =~ "Showing 2 results"

    readonly_alerts_doc =
      render_index(%{
        active_tab: "alerts",
        alerts: alerts,
        alert_evaluation_mode: :active,
        can_manage_alerts?: false
      })

    assert Enum.empty?(LazyHTML.query(readonly_alerts_doc, "[data-testid='alerts-evaluation-not-activated']"))
    assert Enum.empty?(LazyHTML.query(readonly_alerts_doc, "[aria-label='Bulk alert actions']"))
    assert Enum.empty?(LazyHTML.query(readonly_alerts_doc, "#alerts-select-all"))
  end

  test "netflows view gating, query time fallback, loading skeleton, and fallback tab stay intact" do
    overview_doc =
      render_index(%{
        active_tab: "netflows",
        netflow_view: "overview",
        srql: %{enabled: true, page_path: "/observability/netflows", query: "in:flows sort:time:desc", pagination: nil}
      })

    assert overview_doc |> LazyHTML.query("#netflow-window-last_1h") |> LazyHTML.attribute("class") |> Enum.join(" ") =~
             "sr-ui-btn-active"

    refute LazyHTML.text(overview_doc) =~ "Network flow data from NetFlow collectors."

    all_doc =
      render_index(%{
        active_tab: "netflows",
        netflow_view: "all",
        netflows_live?: true,
        srql: %{enabled: true, page_path: "/observability/netflows", query: "in:flows time:last_6h sort:time:desc"}
      })

    assert all_doc |> LazyHTML.query("#netflow-window-last_6h") |> LazyHTML.attribute("class") |> Enum.join(" ") =~
             "sr-ui-btn-active"

    refute all_doc |> LazyHTML.query("#netflow-window-last_1h") |> LazyHTML.attribute("class") |> Enum.join(" ") =~
             "sr-ui-btn-active"

    assert LazyHTML.text(all_doc) =~ "Flow Stream"
    assert LazyHTML.text(all_doc) =~ "Refreshing newest network flow data from NetFlow collectors."

    loading_doc = render_index(%{active_tab: "logs", tab_loading: true})
    assert Enum.count(LazyHTML.query(loading_doc, "#observability-tab-loading[role='status']")) == 1
    assert LazyHTML.attribute(LazyHTML.query(loading_doc, "#observability-tab-content"), "hidden") == [""]

    fallback_doc =
      (&Page.render/1)
      |> render_component(base_assigns(%{active_tab: "unknown", logs: [%{"id" => "l1"}]}))
      |> LazyHTML.from_fragment()

    fallback_text = LazyHTML.text(fallback_doc)
    assert fallback_text =~ "Logs"
    assert fallback_text =~ "Click any log entry to view full details."
    assert fallback_text =~ "Showing 1 result"
  end

  defp render_index(overrides) do
    (&LogLiveIndex.render/1)
    |> render_component(base_assigns(overrides))
    |> LazyHTML.from_fragment()
  end

  defp base_assigns(overrides) do
    scope =
      Scope.for_user(%{
        id: "00000000-0000-0000-0000-000000000001",
        email: "operator@example.test",
        role: :admin,
        timezone: "America/Chicago"
      })

    empty_series = %{bucket_seconds: 300, points: []}
    empty_activity = %{bucket_seconds: 300, keys: [], points: [], colors: %{}}

    false_flags =
      Map.new(
        ~w(tab_loading can_manage_alerts? logs_live? netflows_live? events_live? traces_live? metrics_live? alerts_live? service_filter_notice? service_filter_allowed? netflow_compact?)a,
        &{&1, false}
      )

    empty_lists =
      Map.new(
        ~w(logs traces metrics events alerts netflows otlp_metric_names otlp_metric_series netflow_top_talkers netflow_top_ports netflow_frequent_talkers_packets netflow_frequent_talkers_bytes netflow_geo_heatmap)a,
        &{&1, []}
      )

    empty_maps =
      Map.new(~w(flash netflow_context netflow_arin_lookup netflow_rdns_map netflow_threat_map)a, &{&1, %{}})

    false_flags
    |> Map.merge(empty_lists)
    |> Map.merge(empty_maps)
    |> Map.merge(%{
      current_scope: scope,
      active_tab: "logs",
      alert_evaluation_mode: :active,
      alert_selection: MapSet.new(),
      alert_bulk_result: nil,
      alert_bulk_duration: "1h",
      alert_summary: %{total: 0, pending: 0, acknowledged: 0, resolved: 0, escalated: 0, suppressed: 0},
      summary: %{total: 0, fatal: 0, error: 0, warning: 0, info: 0, debug: 0},
      event_summary: %{total: 0, critical: 0, high: 0, medium: 0, low: 0, time: "last_24h"},
      netflow_summary: %{
        total: 0,
        tcp: 0,
        udp: 0,
        other: 0,
        total_bytes: 0,
        total_packets: 0,
        avg_bps: 0.0,
        avg_pps: 0.0,
        window_seconds: 3600
      },
      trace_cards_window: "last_24h",
      trace_stats: %{total: 0, error_traces: 0, slow_traces: 0},
      trace_latency: %{avg_duration_ms: 0.0, p95_duration_ms: 0.0, service_count: 0, sample_size: 0},
      metrics_stats: %{total: 0, slow_spans: 0, error_spans: 0, error_rate: 0.0, avg_duration_ms: 0.0},
      metrics_view: "samples",
      otlp_selected_metric: nil,
      logs_rollup_status: %{available?: true, healthy?: true},
      trace_rollup_status: %{available?: true, healthy?: true},
      service_stats_scope: nil,
      service_picker: ServicePicker.initial_state(),
      selected_netflow: nil,
      netflow_timeseries: empty_series,
      netflow_timeseries_compare: empty_series,
      netflow_timeseries_stacked: %{bucket_seconds: 300, keys: [], points: []},
      netflow_protocol_activity: empty_activity,
      netflow_app_activity: empty_activity,
      netflow_talker_cidr: nil,
      netflow_compare_mode: "off",
      netflow_geo_side: "dst",
      netflow_sankey_prefix: 24,
      netflow_sankey: %{edges: [], sources: [], mids: [], dests: []},
      netflow_sankey_edges_json: "[]",
      netflow_stack_mode: "ports",
      netflow_graph_mode: "stacked",
      netflow_view: "explorer",
      limit: 50,
      streams: %{logs: [], events: []},
      srql: %{enabled: true, page_path: "/observability/logs", query: "in:logs time:last_24h", pagination: %{}}
    })
    |> Map.merge(overrides)
  end
end
