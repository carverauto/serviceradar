defmodule ServiceRadarWebNGWeb.LogLive.TracesTableTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Components.ServicePicker
  alias ServiceRadarWebNGWeb.LogLive.Index, as: LogLiveIndex
  alias ServiceRadarWebNGWeb.LogLive.TracesTable

  @moduletag :db_free

  test "LogLive.Index renders traces rows, fallbacks, heat scale, and navigation through LogLive.Page and TracesTable" do
    traces = [
      %{
        "trace_id" => "aabbccddeeff00112233445566778899",
        "day" => "2026-08-30",
        "timestamp" => "2026-08-30T18:00:00Z",
        "root_service_name" => "checkout-api",
        "service_name" => "ignored-service",
        "root_span_name" => "POST /orders",
        "span_name" => "ignored.span",
        "duration_ms" => 650.0,
        "span_count" => 7,
        "error_count" => 2
      },
      %{
        "trace_id" => "11223344556677889900AABBCCDDEEFF",
        "timestamp" => "2026-08-30T18:01:00Z",
        "root_service_name" => nil,
        "service_name" => "",
        "service_set" => [nil, "", "payments-worker"],
        "span_name" => "payments.charge",
        "start_time_unix_nano" => 1_700_000_000_000_000_000,
        "end_time_unix_nano" => 1_700_000_003_500_000_000,
        "span_count" => "4",
        "status_code" => 2
      },
      %{
        "trace_id" => "fedcba9876543210fedcba9876543210",
        "day" => "2026-08-30T00:00:00",
        "timestamp" => "2026-08-30T18:02:00Z",
        "service_name" => "gateway-edge",
        "name" => "GET /health",
        "duration_ms" => 18.4,
        "span_count" => 1,
        "error_count" => 0,
        "status_code" => 2
      }
    ]

    doc =
      render_index(%{
        active_tab: "traces",
        traces: traces,
        srql: %{
          enabled: true,
          page_path: "/observability/traces",
          query: "in:otel_trace_summaries time:last_24h sort:timestamp:desc",
          pagination: %{}
        }
      })

    table = LazyHTML.query(doc, "table#traces.sr-ui-table-sm.sr-ui-table-zebra")
    assert Enum.count(table) == 1

    headers =
      table
      |> LazyHTML.query("thead th")
      |> Enum.map(&String.trim(LazyHTML.text(&1)))

    assert headers == ["Time", "Service", "Operation", "Duration", "Spans", "Errors"]

    [summary_row, orphan_row, healthy_row] = table |> LazyHTML.query("tbody tr") |> Enum.to_list()

    # Row 0: root summary with explicit day, slow duration, and explicit error_count
    assert LazyHTML.attribute(summary_row, "id") == ["traces-row-0"]
    assert row_navigate_href(summary_row) == "/observability/traces/aabbccddeeff00112233445566778899?day=2026-08-30"
    assert summary_row |> LazyHTML.attribute("class") |> List.first() =~ "cursor-pointer"

    summary_time =
      LazyHTML.query(summary_row, "time#trace-time-traces-row-s-aabbccddeeff00112233445566778899-d-2026-08-30")

    assert LazyHTML.attribute(summary_time, "datetime") == ["2026-08-30T18:00:00Z"]
    assert LazyHTML.attribute(summary_time, "data-user-time-zone") == ["America/Chicago"]
    assert LazyHTML.attribute(summary_time, "data-user-time-style") == ["full"]

    assert String.trim(LazyHTML.text(LazyHTML.query(summary_row, "#traces-row-0-service"))) == "checkout-api"
    assert LazyHTML.text(summary_row) =~ "POST /orders"
    refute LazyHTML.text(summary_row) =~ "ignored.span"

    slow_dur = LazyHTML.query(summary_row, "span[title='Slow']")
    assert String.trim(LazyHTML.text(slow_dur)) == "650.0ms"
    assert slow_dur |> LazyHTML.attribute("class") |> List.first() =~ "text-amber-400"
    assert String.trim(LazyHTML.text(LazyHTML.query(summary_row, "#traces-row-0-spans"))) == "7"

    summary_err = LazyHTML.query(summary_row, "td:nth-child(6) span")
    assert String.trim(LazyHTML.text(summary_err)) == "2"
    assert summary_err |> LazyHTML.attribute("class") |> List.first() =~ "text-rose-400 font-bold"

    # Row 1: orphan trace falls back to service_set, span_name, unix-nano duration, and status_code == 2
    assert row_navigate_href(orphan_row) == "/observability/traces/11223344556677889900aabbccddeeff"
    assert String.trim(LazyHTML.text(LazyHTML.query(orphan_row, "#traces-row-1-service"))) == "payments-worker"
    assert LazyHTML.text(orphan_row) =~ "payments.charge"

    crit_dur = LazyHTML.query(orphan_row, "span[title='Critical latency']")
    assert String.trim(LazyHTML.text(crit_dur)) == "3.5s"
    assert crit_dur |> LazyHTML.attribute("class") |> List.first() =~ "text-rose-400"
    assert String.trim(LazyHTML.text(LazyHTML.query(orphan_row, "#traces-row-1-spans"))) == "4"

    orphan_err = LazyHTML.query(orphan_row, "td:nth-child(6) span")
    assert String.trim(LazyHTML.text(orphan_err)) == "1"
    assert orphan_err |> LazyHTML.attribute("class") |> List.first() =~ "text-rose-400 font-bold"

    # Row 2: explicit error_count: 0 takes precedence over status_code: 2; naive datetime day normalizes to ISO date
    assert row_navigate_href(healthy_row) == "/observability/traces/fedcba9876543210fedcba9876543210?day=2026-08-30"
    assert String.trim(LazyHTML.text(LazyHTML.query(healthy_row, "#traces-row-2-service"))) == "gateway-edge"
    assert LazyHTML.text(healthy_row) =~ "GET /health"
    assert String.trim(LazyHTML.text(LazyHTML.query(healthy_row, "span[title='Fast (<50ms)']"))) == "18.4ms"

    healthy_err = LazyHTML.query(healthy_row, "td:nth-child(6) span")
    assert String.trim(LazyHTML.text(healthy_err)) == "0"
    assert healthy_err |> LazyHTML.attribute("class") |> List.first() == "text-sr-muted"

    # Non-traces tab does not render table#traces
    logs_doc = render_index(%{active_tab: "logs", traces: traces})
    assert Enum.empty?(LazyHTML.query(logs_doc, "table#traces"))
  end

  test "sort headers toggle direction, preserve non-sort filters, and fall back to default traces query" do
    # Timestamp-sorted query: neither duration nor spans shows a chevron; both target desc
    ts_doc = render_table(%{query: "in:otel_trace_summaries time:last_24h sort:timestamp:desc"})

    assert sort_query(ts_doc, "#traces-sort-duration") ==
             "in:otel_trace_summaries time:last_24h sort:duration_ms:desc"

    assert sort_query(ts_doc, "#traces-sort-spans") ==
             "in:otel_trace_summaries time:last_24h sort:span_count:desc"

    assert Enum.empty?(LazyHTML.query(ts_doc, "#traces-sort-duration span[class*='hero-chevron']"))
    assert Enum.empty?(LazyHTML.query(ts_doc, "#traces-sort-spans span[class*='hero-chevron']"))

    # Bare sort:duration_ms defaults to desc, flips duration to asc, preserves other filters
    dur_desc_doc =
      render_table(%{query: ~s(in:otel_trace_summaries service_name:"checkout-api" span_count:>1 sort:duration_ms)})

    assert sort_query(dur_desc_doc, "#traces-sort-duration") ==
             ~s(in:otel_trace_summaries service_name:"checkout-api" span_count:>1 sort:duration_ms:asc)

    assert sort_query(dur_desc_doc, "#traces-sort-spans") ==
             ~s(in:otel_trace_summaries service_name:"checkout-api" span_count:>1 sort:span_count:desc)

    assert Enum.count(LazyHTML.query(dur_desc_doc, "#traces-sort-duration span.hero-chevron-down")) == 1
    assert Enum.empty?(LazyHTML.query(dur_desc_doc, "#traces-sort-spans span[class*='hero-chevron']"))

    # Active sort:span_count:asc shows chevron-up and flips back to desc
    spans_asc_doc = render_table(%{query: "in:otel_trace_summaries time:last_6h sort:span_count:asc"})

    assert sort_query(spans_asc_doc, "#traces-sort-spans") ==
             "in:otel_trace_summaries time:last_6h sort:span_count:desc"

    assert sort_query(spans_asc_doc, "#traces-sort-duration") ==
             "in:otel_trace_summaries time:last_6h sort:duration_ms:desc"

    assert Enum.count(LazyHTML.query(spans_asc_doc, "#traces-sort-spans span.hero-chevron-up")) == 1
    assert Enum.empty?(LazyHTML.query(spans_asc_doc, "#traces-sort-duration span[class*='hero-chevron']"))

    # Empty or sort-only query falls back to default traces query base
    sort_only_doc = render_table(%{query: "sort:duration_ms:desc"})

    assert sort_query(sort_only_doc, "#traces-sort-duration") ==
             "in:otel_trace_summaries time:last_24h sort:duration_ms:asc"

    assert sort_query(sort_only_doc, "#traces-sort-spans") ==
             "in:otel_trace_summaries time:last_24h sort:span_count:desc"
  end

  test "empty states, invalid trace IDs, missing fields, and row reordering stay safe and stable" do
    empty_doc = render_table(%{traces: [], query: "in:otel_trace_summaries time:last_24h"})
    assert String.trim(LazyHTML.text(LazyHTML.query(empty_doc, "tbody tr td[colspan='6']"))) == "No traces found."

    near_miss_doc = render_table(%{traces: [], query: "in:otel_trace_summaries span_count:>10"})
    assert String.trim(LazyHTML.text(LazyHTML.query(near_miss_doc, "tbody tr td[colspan='6']"))) == "No traces found."

    multi_span_doc = render_table(%{traces: [], query: "in:otel_trace_summaries time:last_24h span_count:>1"})

    assert String.trim(LazyHTML.text(LazyHTML.query(multi_span_doc, "tbody tr td[colspan='6']"))) ==
             "No multi-span traces found. Single-span traces are excluded by this filter."

    # Invalid trace_id and missing optional fields render inert row with safe fallbacks
    inert_doc =
      render_table(%{
        traces: [
          %{
            "trace_id" => "not-a-32-hex-id",
            "day" => "not-a-day",
            "timestamp" => nil,
            "service_set" => "not-a-list"
          }
        ]
      })

    inert_row = LazyHTML.query(inert_doc, "#traces-row-0")
    assert Enum.count(inert_row) == 1
    assert LazyHTML.attribute(inert_row, "phx-click") == []
    refute inert_row |> LazyHTML.attribute("class") |> List.first() =~ "cursor-pointer"
    assert inert_row |> LazyHTML.query("td") |> Enum.at(2) |> LazyHTML.text() |> String.trim() == "—"
    assert inert_row |> LazyHTML.query("td") |> Enum.at(3) |> LazyHTML.text() |> String.trim() == "—"
    assert String.trim(LazyHTML.text(LazyHTML.query(inert_row, "#traces-row-0-spans"))) == "0"
    assert inert_row |> LazyHTML.query("td:nth-child(6) span") |> LazyHTML.text() |> String.trim() == "0"

    # Reordering rows keeps each trace's <time> id attached to its identity and day
    row_a = %{
      "timestamp" => "2026-08-30T18:00:00Z",
      "trace_id" => "aabbccddeeff00112233445566778899",
      "day" => "2026-08-30"
    }

    row_b = %{"timestamp" => "2026-08-30T18:01:00Z", "span_id" => "11f067aa0ba902b8"}

    forward_doc = render_table(%{id: "traces-ord", traces: [row_a, row_b]})
    reverse_doc = render_table(%{id: "traces-ord", traces: [row_b, row_a]})

    assert time_ids_by_datetime(forward_doc) == %{
             "2026-08-30T18:00:00Z" => "trace-time-traces-ord-row-s-aabbccddeeff00112233445566778899-d-2026-08-30",
             "2026-08-30T18:01:00Z" => "trace-time-traces-ord-row-s-11f067aa0ba902b8"
           }

    assert time_ids_by_datetime(reverse_doc) == time_ids_by_datetime(forward_doc)
  end

  defp render_table(overrides) do
    assigns = Map.merge(%{id: "traces", traces: [], query: "", limit: 20, timezone: "Etc/UTC"}, overrides)

    (&TracesTable.traces_table/1)
    |> render_component(assigns)
    |> LazyHTML.from_fragment()
  end

  defp render_index(overrides) do
    (&LogLiveIndex.render/1)
    |> render_component(base_assigns(overrides))
    |> LazyHTML.from_fragment()
  end

  defp sort_query(doc, selector) do
    [href] = doc |> LazyHTML.query(selector) |> LazyHTML.attribute("href")
    uri = URI.parse(href)
    assert uri.path == "/observability/traces"
    uri.query |> URI.decode_query() |> Map.fetch!("q")
  end

  defp row_navigate_href(row) do
    [raw_js] = LazyHTML.attribute(row, "phx-click")
    [["navigate", %{"href" => href}]] = Jason.decode!(raw_js)
    href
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
      active_tab: "traces",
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
        page_path: "/observability/traces",
        query: "in:otel_trace_summaries time:last_24h sort:timestamp:desc",
        pagination: %{}
      }
    })
    |> Map.merge(overrides)
  end
end
