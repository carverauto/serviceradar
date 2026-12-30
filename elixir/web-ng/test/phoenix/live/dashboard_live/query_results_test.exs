defmodule ServiceRadarWebNGWeb.DashboardLive.QueryResultsTest do
  use ExUnit.Case, async: false

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Phoenix.LiveView.Socket
  alias ServiceRadarWebNGWeb.DashboardLive.Index
  alias ServiceRadarWebNGWeb.DashboardLive.Index.QueryResultPresenter
  alias ServiceRadarWebNGWeb.DashboardLive.Index.QueryResults
  alias ServiceRadarWebNGWeb.SRQL.Page

  @moduletag :db_free
  @query ~s(in:timeseries_metrics uid:"sr:host-alpha" metric_type:icmp time:last_1h bucket:5m agg:avg series:metric_name limit:1000)

  setup do
    previous = Application.get_env(:serviceradar_web_ng, :srql_module)
    Application.put_env(:serviceradar_web_ng, :srql_module, __MODULE__)

    on_exit(fn ->
      if previous do
        Application.put_env(:serviceradar_web_ng, :srql_module, previous)
      else
        Application.delete_env(:serviceradar_web_ng, :srql_module)
      end
    end)

    :ok
  end

  test "a metric query routed to the dashboard executes with scope and displays its timestamp, series and value" do
    row = %{"timestamp" => "1999-06-15T00:00:00Z", "series" => "icmp_response_time_ns", "value" => 250_000}
    Process.put(:dashboard_query_response, {:ok, %{"results" => [row]}})

    assert Page.route_target_for_query(@query, "/devices") == {"/dashboard", %{}}
    socket = load_query()
    # The query asks for limit:1000; the results table holds at most one page.
    assert_receive {:dashboard_query, @query, %{limit: 100, scope: %{test_pid: owner}}}
    assert owner == self()
    assert socket.assigns.query_results == [row]

    document = render_results(socket)
    assert LazyHTML.text(LazyHTML.query(document, "#dashboard-query-table")) =~ "icmp_response_time_ns"
    assert LazyHTML.text(document) =~ "250 µs"
    assert LazyHTML.attribute(LazyHTML.query(document, "time"), "datetime") == ["1999-06-15T00:00:00Z"]
  end

  test "empty results and query failures are displayed explicitly" do
    Process.put(:dashboard_query_response, {:ok, %{"results" => []}})
    assert load_query() |> render_results() |> LazyHTML.text() =~ "No results for this query and time window."

    Process.put(:dashboard_query_response, {:error, "invented query failure"})
    document = render_results(load_query())
    assert LazyHTML.text(LazyHTML.query(document, "#dashboard-query-error")) =~ "invented query failure"
  end

  test "pagination executes the next cursor while preserving query and scope" do
    Process.put(:dashboard_query_response, {:ok, %{"results" => [], "pagination" => %{"next_cursor" => "next-page"}}})
    socket = load_query()
    assert_receive {:dashboard_query, @query, _}

    assert {:noreply, socket} = Index.handle_event("srql_paginate", %{"cursor" => "next-page", "page" => "2"}, socket)
    assert_receive {:dashboard_query, @query, %{cursor: "next-page", scope: %{test_pid: owner}}}
    assert owner == self()
    assert socket.assigns.pagination_page == 2
  end

  def query(query, opts) do
    send(opts.scope.test_pid, {:dashboard_query, query, opts})
    Process.get(:dashboard_query_response)
  end

  test "the disconnected render runs no query" do
    Process.put(:dashboard_query_response, {:ok, %{"results" => [%{"id" => "row"}]}})
    socket = load_query(%Socket{assigns: %{__changed__: %{}, current_scope: %{test_pid: self()}}})
    refute_received {:dashboard_query, _, _}
    assert socket.assigns.query_results == []
  end

  test "preserves ordered viz columns beyond 10 columns and keeps 10-column default when viz is absent" do
    ordered_cols = for idx <- 1..15, do: "col_#{String.pad_leading(Integer.to_string(idx), 2, "0")}"
    row = Map.new(ordered_cols, fn col -> {col, "val_#{col}"} end)
    viz = %{"columns" => Enum.map(ordered_cols, &%{"name" => &1})}

    with_viz_html =
      render_component(&QueryResults.render/1,
        rows: [row],
        srql: %{error: nil, pagination: %{}, query: "in:horizon_bgp limit:5", viz: viz},
        limit: 5,
        current_page: 1,
        timezone: "Etc/UTC"
      )

    with_viz_headers =
      with_viz_html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#dashboard-query-table thead th")
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))

    assert with_viz_headers == ordered_cols

    without_viz_html =
      render_component(&QueryResults.render/1,
        rows: [row],
        srql: %{error: nil, pagination: %{}, query: "in:horizon_bgp limit:5"},
        limit: 5,
        current_page: 1,
        timezone: "Etc/UTC"
      )

    without_viz_headers =
      without_viz_html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#dashboard-query-table thead th")
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))

    assert length(without_viz_headers) == 10
  end

  test "falls back to row keys when viz columns do not cover aggregate or projected row shape" do
    devices_viz = %{
      "columns" => [
        %{"name" => "uid"},
        %{"name" => "hostname"},
        %{"name" => "ip"},
        %{"name" => "device_type"}
      ]
    }

    aggregate_html =
      render_component(&QueryResults.render/1,
        rows: [%{"type" => "router", "total" => 5}],
        srql: %{
          error: nil,
          pagination: %{},
          query: "in:devices stats:count() as total by type",
          viz: devices_viz
        },
        limit: 10,
        current_page: 1,
        timezone: "Etc/UTC"
      )

    aggregate_doc = LazyHTML.from_fragment(aggregate_html)

    aggregate_headers =
      aggregate_doc
      |> LazyHTML.query("#dashboard-query-table thead th")
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))

    assert Enum.sort(aggregate_headers) == ["total", "type"]
    refute "uid" in aggregate_headers
    refute "hostname" in aggregate_headers
    assert LazyHTML.text(LazyHTML.query(aggregate_doc, "#dashboard-query-table tbody")) =~ "router"
    assert LazyHTML.text(LazyHTML.query(aggregate_doc, "#dashboard-query-table tbody")) =~ "5"

    ignored_alias_viz = %{"columns" => [%{"field" => "wrong"}, %{name: "also_wrong"}, :atom_col]}

    alias_html =
      render_component(&QueryResults.render/1,
        rows: [%{"event_id" => "evt-1", "pathsense_band" => "unusual"}],
        srql: %{error: nil, pagination: %{}, query: "in:horizon_bgp limit:5", viz: ignored_alias_viz},
        limit: 5,
        current_page: 1,
        timezone: "Etc/UTC"
      )

    alias_headers =
      alias_html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#dashboard-query-table thead th")
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))

    assert Enum.sort(alias_headers) == ["event_id", "pathsense_band"]
  end

  test "metric query results render a compact table, drop empty/unknown columns, preserve zero, and never show raw JSON" do
    rows = [
      %{
        "timestamp" => "2026-12-29T12:00:00Z",
        "metric_name" => "interface_in_octets",
        "metric_type" => "gnmi",
        "value" => 0,
        "device_id" => "sr:router-alpha",
        "agent_id" => "",
        "gateway_id" => "unknown",
        "if_index" => nil,
        "counter_width" => 64,
        "is_delta" => false,
        "metadata" =>
          Jason.encode!(%{
            "schema" => "serviceradar.metric.v1",
            "kind" => "sum",
            "temporality" => "cumulative",
            "source" => ~s({"origin":"gnmi-collector"})
          }),
        "tags" => ~s({"interface":"ethernet-1/1","role":"uplink"})
      },
      %{
        "timestamp" => "2026-12-29T12:05:00Z",
        "metric_name" => "interface_in_octets",
        "metric_type" => "gnmi",
        "value" => 1_048_576,
        "device_id" => "sr:router-alpha",
        "agent_id" => nil,
        "gateway_id" => "unknown",
        "if_index" => nil,
        "counter_width" => 64,
        "is_delta" => false,
        "metadata" =>
          Jason.encode!(%{
            "schema" => "serviceradar.metric.v1",
            "kind" => "sum",
            "temporality" => "cumulative"
          }),
        "tags" => ~s({"interface":"ethernet-1/1","role":"uplink"})
      }
    ]

    html =
      render_component(&QueryResults.render/1,
        rows: rows,
        srql: %{
          error: nil,
          pagination: %{},
          query: "in:timeseries_metrics metric_type:gnmi time:last_15m sort:timestamp:desc"
        },
        limit: 100,
        current_page: 1,
        timezone: "Etc/UTC"
      )

    doc = LazyHTML.from_fragment(html)

    headers =
      doc
      |> LazyHTML.query("#dashboard-query-table thead th")
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))

    assert headers == ["Timestamp", "Metric", "Value", "Target / Device", "Context"]
    table_text = LazyHTML.text(LazyHTML.query(doc, "#dashboard-query-table"))
    assert table_text =~ "interface_in_octets"
    assert table_text =~ "gnmi"
    assert table_text =~ "Sum"
    assert table_text =~ "0 B"
    assert table_text =~ "1 MiB"
    assert table_text =~ "sr:router-alpha"
    assert table_text =~ "ethernet-1/1"
    assert table_text =~ "Temporality: cumulative"
    assert table_text =~ "64-bit"
    refute table_text =~ "serviceradar.metric.v1"
    refute table_text =~ ~s({"schema":)
    refute table_text =~ ~s({"interface":)

    assert LazyHTML.attribute(LazyHTML.query(doc, ~s(a[href="/devices/sr%3Arouter-alpha"])), "href") == [
             "/devices/sr%3Arouter-alpha",
             "/devices/sr%3Arouter-alpha"
           ]
  end

  test "generic query results omit empty and unknown optional columns and decode JSON strings" do
    rows = [
      %{
        "timestamp" => "2026-12-29T12:00:00Z",
        "name" => "edge-event",
        "gateway_id" => "unknown",
        "empty_field" => "",
        "empty_json" => "{}",
        "empty_list" => "[]",
        "payload" => Jason.encode!(%{"ingress_id" => "ing-1", "nested" => %{"tier" => "core"}})
      }
    ]

    html =
      render_component(&QueryResults.render/1,
        rows: rows,
        srql: %{error: nil, pagination: %{}, query: "in:events limit:10"},
        limit: 10,
        current_page: 1,
        timezone: "Etc/UTC"
      )

    doc = LazyHTML.from_fragment(html)

    headers =
      doc
      |> LazyHTML.query("#dashboard-query-table thead th")
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))

    assert "timestamp" in headers
    assert "name" in headers
    assert "payload" in headers
    refute "gateway_id" in headers
    refute "empty_field" in headers
    refute "empty_json" in headers
    refute "empty_list" in headers

    body_text = LazyHTML.text(LazyHTML.query(doc, "#dashboard-query-table tbody"))
    assert body_text =~ "Ingress ID: ing-1"
    assert body_text =~ "Nested · Tier: core"
    refute body_text =~ ~s({"ingress_id":)
  end

  test "suggest_visual_type chooses gauge, bar, and line from metric semantics" do
    assert QueryResultPresenter.suggest_visual_type(%{"metric_name" => "cpu_utilization_pct", "value" => 42.5}, [
             %{value: 40.0},
             %{value: 42.5}
           ]) == :gauge

    assert QueryResultPresenter.suggest_visual_type(
             %{"metric_name" => "interface_mtu", "metadata" => %{"kind" => "gauge"}},
             [%{value: 1500}]
           ) == :gauge

    assert QueryResultPresenter.suggest_visual_type(
             %{"metric_name" => "interface_mtu", "metadata" => %{"kind" => "gauge"}},
             [%{value: 1500}, %{value: 9000}]
           ) == :line

    assert QueryResultPresenter.suggest_visual_type(
             %{"metric_name" => "interface_in_octets", "is_delta" => true},
             [%{value: 100}, %{value: 200}]
           ) == :bar

    assert QueryResultPresenter.suggest_visual_type(
             %{"metric_name" => "interface_fcs_errors", "metadata" => %{"kind" => "sum", "temporality" => "cumulative"}},
             [%{value: 1}, %{value: 3}]
           ) == :bar

    assert QueryResultPresenter.suggest_visual_type(
             %{"metric_name" => "interface_in_octets", "metadata" => %{"kind" => "sum", "temporality" => "cumulative"}},
             [%{value: 1000}, %{value: 2000}]
           ) == :line
  end

  test "build_series_query emits device_id, if_index or tags.interface, and tags.worker" do
    srql = %{query: "in:timeseries_metrics metric_type:gnmi time:last_15m sort:timestamp:desc"}

    indexed_row = %{
      "metric_name" => "interface_in_octets",
      "metric_type" => "gnmi",
      "device_id" => "sr:11111111-2222-3333-4444-555555555555",
      "tags" => %{"if_index" => 7}
    }

    indexed_query = QueryResultPresenter.build_series_query(srql, indexed_row)
    assert indexed_query =~ "in:timeseries_metrics"
    assert indexed_query =~ ~s(metric_name:"interface_in_octets")
    assert indexed_query =~ ~s(metric_type:"gnmi")
    assert indexed_query =~ ~s(device_id:"sr:11111111-2222-3333-4444-555555555555")
    assert indexed_query =~ ~s(if_index:"7")
    assert indexed_query =~ "time:last_15m"
    assert indexed_query =~ "sort:timestamp:asc limit:200"
    refute indexed_query =~ "uid:"
    refute indexed_query =~ "series_key:"

    gnmi_iface_row = %{
      "metric_name" => "interface.in_octets",
      "metric_type" => "gnmi",
      "device_id" => "sr:11111111-2222-3333-4444-555555555555",
      "if_index" => nil,
      "tags" => %{"interface" => "mgmt0"}
    }

    gnmi_iface_query = QueryResultPresenter.build_series_query(srql, gnmi_iface_row)
    assert gnmi_iface_query =~ ~s(device_id:"sr:11111111-2222-3333-4444-555555555555")
    assert gnmi_iface_query =~ ~s(tags.interface:"mgmt0")
    refute gnmi_iface_query =~ "if_index:"

    collector_row = %{
      "metric_name" => "gnmi.collector.puback_latency_ns",
      "metric_type" => "gnmi",
      "device_id" => "gnmi-collector:site-a:collector-00000000-0000-0000-0000-000000000001",
      "tags" => %{"worker" => "core-0", "producer_kind" => "collector"}
    }

    collector_query = QueryResultPresenter.build_series_query(srql, collector_row)
    assert collector_query =~ ~s(device_id:"gnmi-collector:site-a:collector-00000000-0000-0000-0000-000000000001")
    assert collector_query =~ ~s(tags.worker:"core-0")
  end

  test "collector self-telemetry formats ns as µs, renders non-link Collector badge, isolates series_key, and populates summary cards" do
    collector_id = "gnmi-collector:site-a:collector-00000000-0000-0000-0000-000000000001"
    producer_id = "collector-00000000-0000-0000-0000-000000000001"

    rows = [
      %{
        "timestamp" => "2026-12-29T12:05:00Z",
        "metric_name" => "gnmi.collector.puback_latency_ns",
        "metric_type" => "gnmi",
        "series_key" => "sk-core-0",
        "value" => 461_670.0,
        "device_id" => collector_id,
        "tags" => %{"worker" => "core-0", "producer_kind" => "collector", "producer_id" => producer_id},
        "metadata" => %{"unit" => "ns", "kind" => "gauge"}
      },
      %{
        "timestamp" => "2026-12-29T12:00:00Z",
        "metric_name" => "gnmi.collector.puback_latency_ns",
        "metric_type" => "gnmi",
        "series_key" => "sk-core-0",
        "value" => 400_000.0,
        "device_id" => collector_id,
        "tags" => %{"worker" => "core-0", "producer_kind" => "collector", "producer_id" => producer_id},
        "metadata" => %{"unit" => "ns", "kind" => "gauge"}
      },
      %{
        "timestamp" => "2026-12-29T12:02:00Z",
        "metric_name" => "gnmi.collector.puback_latency_ns",
        "metric_type" => "gnmi",
        "series_key" => "sk-edge-1",
        "value" => 999_000.0,
        "device_id" => collector_id,
        "tags" => %{"worker" => "edge-1", "producer_kind" => "collector", "producer_id" => producer_id},
        "metadata" => %{"unit" => "ns", "kind" => "gauge"}
      },
      %{
        "timestamp" => "2026-12-29T12:05:00Z",
        "metric_name" => "gnmi.collector.active_sessions",
        "metric_type" => "gnmi",
        "series_key" => "sk-sessions",
        "value" => 4,
        "device_id" => collector_id,
        "tags" => %{"worker" => "core-0", "producer_kind" => "collector", "producer_id" => producer_id},
        "metadata" => %{"unit" => "1", "kind" => "gauge"}
      },
      %{
        "timestamp" => "2026-12-29T12:05:00Z",
        "metric_name" => "gnmi.collector.dropped_points",
        "metric_type" => "gnmi",
        "series_key" => "sk-drops",
        "value" => 2,
        "device_id" => collector_id,
        "tags" => %{"worker" => "core-0", "producer_kind" => "collector", "producer_id" => producer_id},
        "metadata" => %{"unit" => "1", "kind" => "sum"}
      }
    ]

    # series_key isolates core-0 from edge-1
    pts = QueryResultPresenter.build_series_points(rows, hd(rows))
    assert Enum.map(pts, & &1.value) == [400_000.0, 461_670.0]

    # visual suggestions for collector metrics
    assert QueryResultPresenter.suggest_visual_type(%{"metric_name" => "gnmi.collector.active_sessions"}, [%{value: 4}]) ==
             :gauge

    assert QueryResultPresenter.suggest_visual_type(
             %{"metric_name" => "gnmi.collector.publish_queue_depth"},
             [%{value: 0}]
           ) == :gauge

    assert QueryResultPresenter.suggest_visual_type(%{"metric_name" => "gnmi.collector.dropped_points"}, [%{value: 2}]) ==
             :bar

    assert QueryResultPresenter.suggest_visual_type(%{"metric_name" => "gnmi.collector.reconnects"}, [%{value: 1}]) ==
             :bar

    assert QueryResultPresenter.suggest_visual_type(%{"metric_name" => "gnmi.collector.gap_events"}, [%{value: 3}]) ==
             :bar

    # Rendered summary panel & table have no broken /devices/gnmi-collector:... link
    html =
      render_component(&QueryResults.render/1,
        rows: rows,
        srql: %{
          error: nil,
          pagination: %{},
          query: ~s(in:timeseries_metrics metric_name:"gnmi.collector.%" time:last_15m sort:timestamp:desc)
        },
        limit: 100,
        current_page: 1,
        timezone: "Etc/UTC"
      )

    doc = LazyHTML.from_fragment(html)
    summary_panel = LazyHTML.query(doc, "#dashboard-query-summary-panel")
    refute Enum.empty?(summary_panel)
    assert length(Enum.to_list(LazyHTML.query(summary_panel, "[id^='dashboard-query-summary-card-']"))) == 4

    summary_text = LazyHTML.text(summary_panel)
    assert summary_text =~ "461.7 µs"
    assert summary_text =~ "gNMI Collector"
    assert summary_text =~ "core-0"

    table_text = LazyHTML.text(LazyHTML.query(doc, "#dashboard-query-table"))
    assert table_text =~ "461.7 µs"
    assert table_text =~ "gNMI Collector"
    assert table_text =~ "site-a"
    assert table_text =~ "core-0"
    assert Enum.empty?(LazyHTML.query(doc, ~s(a[href*="gnmi-collector"])))

    # Clicking collector row opens modal with non-link Producer/Collector ID fields
    socket = %Socket{
      transport_pid: self(),
      assigns: %{
        __changed__: %{},
        current_scope: %{test_pid: self()},
        query_results: rows,
        srql: %{
          error: nil,
          pagination: %{},
          query: ~s(in:timeseries_metrics metric_name:"gnmi.collector.%" time:last_15m sort:timestamp:desc)
        },
        limit: 100,
        pagination_page: 1
      }
    }

    {:noreply, modal_socket} = Index.handle_event("open_query_result_detail", %{"index" => "0"}, socket)
    modal_doc = render_results(modal_socket)
    modal = LazyHTML.query(modal_doc, "#query-result-detail-modal")
    modal_text = LazyHTML.text(modal)
    assert modal_text =~ "gNMI Collector"
    assert modal_text =~ producer_id
    assert modal_text =~ "site-a"
    assert modal_text =~ "core-0"
    assert Enum.empty?(LazyHTML.query(modal, ~s(a[href*="gnmi-collector"])))
  end

  test "clicking a metric row opens Metric Details modal with decoded metadata, exact chart props, mode switching, and clean close" do
    row_1 = %{
      "timestamp" => "2026-12-29T12:00:00Z",
      "metric_name" => "interface_fcs_errors",
      "metric_type" => "gnmi",
      "value" => 2,
      "device_id" => "sr:router-beta",
      "gateway_id" => "unknown",
      "target_device_ip" => "192.0.2.10",
      "counter_width" => 64,
      "is_delta" => true,
      "metadata" =>
        Jason.encode!(%{
          "schema" => "serviceradar.metric.v1",
          "kind" => "sum",
          "temporality" => "delta",
          "collector" => ~s({"ingress_id":"ing-9"})
        }),
      "tags" => Jason.encode!(%{"interface" => "eth0", "labels" => ["edge", "primary"]})
    }

    row_2 = Map.merge(row_1, %{"timestamp" => "2026-12-29T12:05:00Z", "value" => 6})

    Process.put(:dashboard_query_response, {:ok, %{"results" => [row_1, row_2]}})

    metric_query = "in:timeseries_metrics metric_type:gnmi time:last_15m sort:timestamp:desc"
    {:noreply, socket} = Index.handle_params(%{"q" => metric_query}, "/dashboard", connected_socket())

    assert {:noreply, socket} = Index.handle_event("open_query_result_detail", %{"index" => "0"}, socket)
    assert socket.assigns.selected_query_result.index == 0
    assert socket.assigns.query_result_series_loading == true
    assert is_reference(socket.assigns.query_result_series_ref)

    doc = render_results(socket)
    modal = LazyHTML.query(doc, "#query-result-detail-modal")
    modal_text = LazyHTML.text(modal)

    assert modal_text =~ "Metric Details"
    assert modal_text =~ "Bar Chart"
    assert modal_text =~ "Latest"
    assert modal_text =~ "6"
    assert modal_text =~ "2"
    assert modal_text =~ "4"
    assert modal_text =~ "Samples"
    assert modal_text =~ "192.0.2.10"
    assert modal_text =~ "eth0"
    assert modal_text =~ "Collector · Ingress ID"
    assert modal_text =~ "ing-9"
    assert modal_text =~ "edge"
    assert modal_text =~ "primary"
    refute modal_text =~ "Gateway ID"
    refute modal_text =~ ~s({"schema":)
    refute modal_text =~ ~s({"ingress_id":)

    # Verify exact DashboardPanelChart JSON prop shape
    [raw_props] = LazyHTML.attribute(LazyHTML.query(doc, "#query-result-detail-chart"), "data-props")
    props = Jason.decode!(raw_props)
    assert props["chart"]["type"] == "axis"
    assert props["chart"]["style"] == "bar"
    assert props["chart"]["name_type"] == "datetime"
    assert length(props["chart"]["points"]) == 2

    # Switch to gauge mode
    assert {:noreply, socket} = Index.handle_event("select_query_result_chart_mode", %{"mode" => "gauge"}, socket)
    gauge_doc = render_results(socket)
    [gauge_props_raw] = LazyHTML.attribute(LazyHTML.query(gauge_doc, "#query-result-detail-chart"), "data-props")
    gauge_props = Jason.decode!(gauge_props_raw)
    assert gauge_props["chart"]["type"] == "gauge"
    assert is_number(gauge_props["chart"]["percent"])
    assert gauge_props["chart"]["percent"] >= 0.0 and gauge_props["chart"]["percent"] <= 100.0

    # Switch to line mode
    assert {:noreply, socket} = Index.handle_event("select_query_result_chart_mode", %{"mode" => "line"}, socket)
    line_doc = render_results(socket)
    [line_props_raw] = LazyHTML.attribute(LazyHTML.query(line_doc, "#query-result-detail-chart"), "data-props")
    line_props = Jason.decode!(line_props_raw)
    assert line_props["chart"]["type"] == "axis"
    assert line_props["chart"]["style"] == "line"

    # Async series result merges cleanly
    ref = socket.assigns.query_result_series_ref
    row_3 = Map.merge(row_1, %{"timestamp" => "2026-12-29T12:10:00Z", "value" => 10})

    assert {:noreply, socket} =
             Index.handle_async({:query_result_series, ref}, {:ok, {:ok, [row_1, row_2, row_3]}}, socket)

    refute socket.assigns.query_result_series_loading
    assert length(socket.assigns.query_result_series) == 3

    # Close cleanly
    assert {:noreply, socket} = Index.handle_event("close_query_result_detail", %{}, socket)
    assert is_nil(socket.assigns.selected_query_result)
    assert socket |> render_results() |> LazyHTML.query("#query-result-detail-modal") |> Enum.empty?()
  end

  test "generic row opens Record Details modal with recursively decoded details and no raw JSON" do
    row = %{
      "id" => "evt-42",
      "timestamp" => "2026-12-29T12:00:00Z",
      "status" => "healthy",
      "empty_note" => "",
      "details" => Jason.encode!(%{"origin" => "synthetic", "flags" => ["verified", "audit"]})
    }

    socket =
      %Socket{
        transport_pid: self(),
        assigns: %{
          __changed__: %{},
          current_scope: %{test_pid: self()},
          query_results: [row],
          srql: %{error: nil, pagination: %{}, query: "in:events limit:10"},
          limit: 10,
          pagination_page: 1
        }
      }

    assert {:noreply, socket} = Index.handle_event("open_query_result_detail", %{"index" => "0"}, socket)
    doc = render_results(socket)
    modal_text = doc |> LazyHTML.query("#query-result-detail-modal") |> LazyHTML.text()

    assert modal_text =~ "Record Details"
    assert modal_text =~ "evt-42"
    assert modal_text =~ "healthy"
    assert modal_text =~ "synthetic"
    assert modal_text =~ "verified"
    assert modal_text =~ "audit"
    refute modal_text =~ "Empty Note"
    refute modal_text =~ ~s({"origin":)
    assert doc |> LazyHTML.query("#query-result-detail-chart-section") |> Enum.empty?()
  end

  defp load_query(socket \\ connected_socket()) do
    {:noreply, socket} = Index.handle_params(%{"q" => @query}, "/dashboard?#{URI.encode_query(%{"q" => @query})}", socket)
    socket
  end

  defp connected_socket do
    %Socket{transport_pid: self(), assigns: %{__changed__: %{}, current_scope: %{test_pid: self()}}}
  end

  defp render_results(socket) do
    (&QueryResults.render/1)
    |> render_component(
      rows: socket.assigns.query_results,
      srql: socket.assigns.srql,
      limit: socket.assigns.limit,
      current_page: socket.assigns.pagination_page,
      timezone: "Etc/UTC",
      selected_result: Map.get(socket.assigns, :selected_query_result),
      series_rows: Map.get(socket.assigns, :query_result_series, []),
      series_loading: Map.get(socket.assigns, :query_result_series_loading, false),
      series_error: Map.get(socket.assigns, :query_result_series_error),
      chart_mode: Map.get(socket.assigns, :query_result_chart_mode, "auto")
    )
    |> LazyHTML.from_fragment()
  end
end
