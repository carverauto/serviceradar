defmodule ServiceRadarWebNGWeb.LogLive.MetricsTableTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Components.ServicePicker
  alias ServiceRadarWebNGWeb.LogLive.Index, as: LogLiveIndex
  alias ServiceRadarWebNGWeb.LogLive.MetricsTable

  @moduletag :db_free

  test "LogLive.Index renders multi-type metrics through LogLive.Page and LogLive.MetricsTable" do
    metrics = [
      %{
        "timestamp" => "2026-08-30T18:00:00Z",
        "service_name" => "checkout-api",
        "metric_type" => "span",
        "grpc_service" => "orders.v1.OrderService",
        "grpc_method" => "Submit",
        "span_name" => "fallback.span",
        "span_id" => "00f067aa0ba902b7",
        "trace_id" => "aabbccddeeff00112233445566778899",
        "duration_ms" => 650.0,
        "is_slow" => true
      },
      %{
        "timestamp" => "2026-08-30T18:01:00Z",
        "service_name" => "gateway-edge",
        "metric_type" => "histogram",
        "http_method" => "POST",
        "http_route" => "/v1/ingest",
        "trace_id" => "11223344556677889900aabbccddeeff",
        "duration_ms" => 180.0
      },
      %{
        "timestamp" => "2026-08-30T18:02:00Z",
        "service_name" => "collector-agent",
        "metric_type" => "sum",
        "span_name" => "collector.dropped.events",
        "unit" => "1",
        "value" => 1500
      },
      %{
        "timestamp" => "2026-08-30T18:03:00Z",
        "service_name" => "worker-pool",
        "metric_type" => "gauge",
        "span_name" => "worker.memory.bytes",
        "unit" => "bytes",
        "value" => 4096
      },
      %{
        "timestamp" => "2026-08-30T18:04:00Z",
        "service_name" => "auth-svc",
        "metric_type" => "counter",
        "span_name" => "auth.tokens.issued",
        "unit" => "1",
        "value" => 42
      }
    ]

    doc =
      render_index(%{
        active_tab: "metrics",
        metrics_view: "samples",
        metrics: metrics,
        srql: %{
          enabled: true,
          page_path: "/observability/metrics",
          query: "in:otel_metrics time:last_1h sort:timestamp:desc",
          pagination: %{}
        }
      })

    assert LazyHTML.text(LazyHTML.query(doc, "#metrics-pane-label-samples")) =~
             "Span samples (slow-span exemplars)"

    table = LazyHTML.query(doc, "table#metrics.sr-ui-table-sm.sr-ui-table-zebra")
    assert Enum.count(table) == 1

    headers =
      table
      |> LazyHTML.query("thead th")
      |> Enum.map(&String.trim(LazyHTML.text(&1)))

    assert headers == ["Time", "Service", "Type", "Operation", "Value", "Trend", "Logs"]

    rows = LazyHTML.query(table, "tbody tr")
    assert Enum.count(rows) == 5

    [span_row, hist_row, sum_row, gauge_row, counter_row] = Enum.to_list(rows)

    # Row 0: slow gRPC span with span_id and trace_id links
    assert LazyHTML.attribute(span_row, "id") == ["metrics-row-0"]

    span_time = LazyHTML.query(span_row, "time#metric-time-metrics-row-s-00f067aa0ba902b7")
    assert LazyHTML.attribute(span_time, "datetime") == ["2026-08-30T18:00:00Z"]
    assert LazyHTML.attribute(span_time, "data-user-time-zone") == ["America/Chicago"]
    assert LazyHTML.attribute(span_time, "data-user-time-style") == ["full"]

    assert LazyHTML.text(LazyHTML.query(span_row, "#metrics-row-0-service")) =~ "checkout-api"
    assert badge_present?(span_row, "sr-ui-badge-warning", "span sample")

    span_op_link = LazyHTML.query(span_row, "a[href='/observability/metrics/00f067aa0ba902b7']")
    assert Enum.count(span_op_link) == 1
    assert String.trim(LazyHTML.text(span_op_link)) == "orders.v1.OrderService/Submit"

    span_value = LazyHTML.query(span_row, "span[title='Slow']")
    assert String.trim(LazyHTML.text(span_value)) == "650.0ms"
    assert span_value |> LazyHTML.attribute("class") |> List.first() =~ "text-amber-400"
    refute LazyHTML.text(span_row) =~ "cumulative"

    # metric_viz renders slow span bar and SLOW marker
    assert Enum.count(LazyHTML.query(span_row, "div[title='650.0ms']")) == 1
    assert Enum.count(LazyHTML.query(span_row, "div[title='500ms threshold']")) == 1
    assert LazyHTML.text(span_row) =~ "SLOW"

    # Correlated logs link keeps exact ±1h UTC bounds for the trace
    [span_logs_href] =
      span_row
      |> LazyHTML.query("a[aria-label='View correlated logs']")
      |> LazyHTML.attribute("href")

    span_logs_uri = URI.parse(span_logs_href)
    assert span_logs_uri.path == "/observability/logs"

    assert URI.decode_query(span_logs_uri.query) == %{
             "q" =>
               ~s(in:logs trace_id:"aabbccddeeff00112233445566778899" time:[2026-08-30T17:00:00Z,2026-08-30T19:00:00Z] sort:timestamp:desc)
           }

    # Row 1: histogram with HTTP route, no span_id link, trace_id-keyed time and correlation
    assert Enum.count(LazyHTML.query(hist_row, "time#metric-time-metrics-row-s-11223344556677889900aabbccddeeff")) == 1
    assert badge_present?(hist_row, "sr-ui-badge-info", "histogram")
    assert LazyHTML.text(hist_row) =~ "POST /v1/ingest"
    assert Enum.empty?(LazyHTML.query(hist_row, "a[href^='/observability/metrics/']"))
    assert String.trim(LazyHTML.text(LazyHTML.query(hist_row, "span[title='OK']"))) == "180.0ms"
    assert Enum.count(LazyHTML.query(hist_row, "div[title='180.0ms']")) == 1
    assert Enum.count(LazyHTML.query(hist_row, "a[aria-label='View correlated logs']")) == 1

    # Row 2: cumulative sum without span_id or trace_id
    assert badge_present?(sum_row, "sr-ui-badge-ghost", "sum (cumulative)")
    assert LazyHTML.text(sum_row) =~ "collector.dropped.events"
    assert LazyHTML.text(sum_row) =~ "1.5k"
    assert LazyHTML.text(sum_row) =~ "cumulative"
    assert Enum.empty?(LazyHTML.query(sum_row, "a[href^='/observability/metrics/']"))
    assert Enum.empty?(LazyHTML.query(sum_row, "a[aria-label='View correlated logs']"))

    # Rows 3 & 4: gauge (bytes) and counter badges/values
    assert badge_present?(gauge_row, "sr-ui-badge-success", "gauge")
    assert LazyHTML.text(gauge_row) =~ "4.0 KB"
    assert badge_present?(counter_row, "sr-ui-badge-primary", "counter")
    assert LazyHTML.text(counter_row) =~ "42"
  end

  test "empty state, missing fields, escaped trace_id, and row reordering stay safe and stable" do
    empty_doc =
      (&MetricsTable.metrics_table/1)
      |> render_component(%{id: "metrics-empty", metrics: [], timezone: "Etc/UTC"})
      |> LazyHTML.from_fragment()

    assert Enum.count(LazyHTML.query(empty_doc, "table#metrics-empty")) == 1
    empty_cell = LazyHTML.query(empty_doc, "tbody tr td[colspan='7']")
    assert Enum.count(empty_cell) == 1
    assert String.trim(LazyHTML.text(empty_cell)) == "No metrics found."

    edge_rows = [
      %{
        "timestamp" => nil,
        "service_name" => nil,
        "metric_type" => "",
        "span_id" => "",
        "trace_id" => ""
      },
      %{
        "timestamp" => "not-a-timestamp",
        "service_name" => "edge-proxy",
        "metric_type" => "span",
        "span_name" => "edge.forward",
        "span_id" => "span-edge-1",
        "trace_id" => ~s(trace"1\\a),
        "duration_ms" => 3500.0
      }
    ]

    edge_doc =
      (&MetricsTable.metrics_table/1)
      |> render_component(%{
        id: "metrics-edge",
        metrics: edge_rows,
        query: "in:otel_metrics",
        timezone: "Etc/UTC"
      })
      |> LazyHTML.from_fragment()

    [blank_row, escaped_row] = edge_doc |> LazyHTML.query("tbody tr") |> Enum.to_list()

    assert badge_present?(blank_row, "sr-ui-badge-ghost", "—")
    assert Enum.empty?(LazyHTML.query(blank_row, "a[href^='/observability/metrics/']"))
    assert Enum.empty?(LazyHTML.query(blank_row, "a[aria-label='View correlated logs']"))
    assert blank_row |> LazyHTML.query("td") |> Enum.at(6) |> LazyHTML.text() |> String.trim() == "—"

    # Critical latency heat scale and escaped trace_id with last_24h fallback
    crit_value = LazyHTML.query(escaped_row, "span[title='Critical latency']")
    assert String.trim(LazyHTML.text(crit_value)) == "3.5s"
    assert crit_value |> LazyHTML.attribute("class") |> List.first() =~ "text-rose-400"

    [escaped_href] =
      escaped_row
      |> LazyHTML.query("a[aria-label='View correlated logs']")
      |> LazyHTML.attribute("href")

    assert URI.decode_query(URI.parse(escaped_href).query) == %{
             "q" => ~s(in:logs trace_id:"trace\\"1\\\\a" time:last_24h sort:timestamp:desc)
           }

    # Reordering identified rows preserves each row's time element id
    row_a = %{"timestamp" => "2026-08-30T18:00:00Z", "span_id" => "aaaa1111bbbb2222", "metric_type" => "span"}
    row_b = %{"timestamp" => "2026-08-30T18:01:00Z", "trace_id" => "cccc3333dddd4444", "metric_type" => "gauge"}

    forward_doc =
      (&MetricsTable.metrics_table/1)
      |> render_component(%{id: "metrics-ord", metrics: [row_a, row_b], timezone: "Etc/UTC"})
      |> LazyHTML.from_fragment()

    reverse_doc =
      (&MetricsTable.metrics_table/1)
      |> render_component(%{id: "metrics-ord", metrics: [row_b, row_a], timezone: "Etc/UTC"})
      |> LazyHTML.from_fragment()

    assert time_ids_by_datetime(forward_doc) == %{
             "2026-08-30T18:00:00Z" => "metric-time-metrics-ord-row-s-aaaa1111bbbb2222",
             "2026-08-30T18:01:00Z" => "metric-time-metrics-ord-row-s-cccc3333dddd4444"
           }

    assert time_ids_by_datetime(reverse_doc) == time_ids_by_datetime(forward_doc)
  end

  test "LogLive.Page gates metrics_table to the samples view" do
    sample = %{
      "timestamp" => "2026-08-30T18:00:00Z",
      "service_name" => "ingestor-svc",
      "metric_type" => "span",
      "span_name" => "db.query",
      "duration_ms" => 25.0
    }

    points_doc =
      render_index(%{
        active_tab: "metrics",
        metrics_view: "points",
        metrics: [sample],
        otlp_metric_names: [%{name: "http.server.duration", type: "histogram", unit: "ms", points: 10}],
        otlp_selected_metric: "http.server.duration"
      })

    assert Enum.count(LazyHTML.query(points_doc, "#metrics-pane-label-points")) == 1
    assert Enum.empty?(LazyHTML.query(points_doc, "table#metrics"))
  end

  defp render_index(overrides) do
    (&LogLiveIndex.render/1)
    |> render_component(base_assigns(overrides))
    |> LazyHTML.from_fragment()
  end

  defp badge_present?(doc, variant_class, expected_label) do
    doc
    |> LazyHTML.query("span.sr-ui-badge.#{variant_class}")
    |> Enum.any?(fn node -> String.trim(LazyHTML.text(node)) == expected_label end)
  end

  defp time_ids_by_datetime(doc) do
    doc
    |> LazyHTML.query("time")
    |> Map.new(fn node ->
      {node |> LazyHTML.attribute("datetime") |> List.first(), node |> LazyHTML.attribute("id") |> List.first()}
    end)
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
      Map.new(~w(flash netflow_context netflow_arin_lookup netflow_rdns_map netflow_threat_map pagination)a, &{&1, %{}})

    false_flags
    |> Map.merge(empty_lists)
    |> Map.merge(empty_maps)
    |> Map.merge(%{
      current_scope: scope,
      active_tab: "metrics",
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
      srql: %{
        enabled: true,
        page_path: "/observability/metrics",
        query: "in:otel_metrics time:last_1h sort:timestamp:desc",
        pagination: %{}
      }
    })
    |> Map.merge(overrides)
  end
end
