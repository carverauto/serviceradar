defmodule ServiceRadarWebNGWeb.LogLive.NetflowPresetsTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Components.ServicePicker
  alias ServiceRadarWebNGWeb.LogLive.Index, as: LogLiveIndex
  alias ServiceRadarWebNGWeb.LogLive.NetflowPresets

  @moduletag :db_free

  @expected_presets [
    {"Recent", "in:flows time:last_1h sort:time:desc"},
    {"Top Bytes", "in:flows time:last_1h sort:bytes_total:desc"},
    {"Top Packets", "in:flows time:last_1h sort:packets_total:desc"},
    {"TCP", "in:flows time:last_1h proto:6 sort:bytes_total:desc"},
    {"UDP", "in:flows time:last_1h proto:17 sort:bytes_total:desc"}
  ]

  test "LogLive.Index renders all 5 NetFlow presets with exact SRQL queries and preserved view params" do
    doc =
      render_index(%{
        netflow_view: "explorer",
        netflows_live?: true,
        netflow_compact?: true,
        netflow_talker_cidr: 24,
        netflow_compare_mode: "previous",
        netflow_geo_side: "src",
        netflow_sankey_prefix: 16,
        netflow_stack_mode: "talkers",
        netflow_graph_mode: "lines",
        limit: 25,
        srql: %{
          enabled: true,
          page_path: "/observability/netflows",
          query: "in:flows time:last_1h proto:6 sort:bytes_total:desc",
          pagination: %{}
        }
      })

    preset_links = preset_links_by_label(doc)

    expected_labels = Enum.map(@expected_presets, &elem(&1, 0))

    rendered_preset_labels =
      doc
      |> LazyHTML.query("a[data-phx-link='patch']")
      |> Enum.map(&String.trim(LazyHTML.text(&1)))
      |> Enum.filter(&(&1 in expected_labels))

    assert rendered_preset_labels == expected_labels

    for {label, expected_query} <- @expected_presets do
      node = Map.fetch!(preset_links, label)
      params = patch_params(node)

      assert params == %{
               "q" => expected_query,
               "limit" => "25",
               "compact" => "1",
               "talker_cidr" => "24",
               "compare" => "previous",
               "geo" => "src",
               "sankey_prefix" => "16",
               "stack" => "talkers",
               "graph" => "lines",
               "view" => "explorer"
             }

      if label == "TCP" do
        assert active_button?(node)
      else
        refute active_button?(node)
      end
    end

    live_toggle = LazyHTML.query(doc, "#netflows-live-toggle")
    assert Enum.count(live_toggle) == 1
    assert LazyHTML.attribute(live_toggle, "phx-click") == ["toggle_netflows_live"]
    assert LazyHTML.attribute(live_toggle, "title") == ["Pause live flow refresh"]
    assert has_class?(live_toggle, "sr-ui-btn-primary")
    assert active_button?(live_toggle)

    live_status = LazyHTML.query(doc, "#netflows-live-status")
    assert String.trim(LazyHTML.text(live_status)) == "On"
    assert has_class?(live_status, "sr-ui-badge-success")

    compact_node = Map.fetch!(preset_links, "Compact")
    assert active_button?(compact_node)
    compact_params = patch_params(compact_node)
    assert compact_params["q"] == "in:flows time:last_1h proto:6 sort:bytes_total:desc"
    refute Map.has_key?(compact_params, "compact")
    assert compact_params["talker_cidr"] == "24"
    assert compact_params["view"] == "explorer"
  end

  test "preset matching trims whitespace, rejects altered queries, and handles live/compact/IOC/tag controls" do
    # Leading/trailing whitespace around a preset query still marks that exact preset active.
    trimmed_doc =
      render_presets(%{
        srql: %{page_path: "/observability/netflows", query: "  in:flows time:last_1h proto:17 sort:bytes_total:desc  "},
        limit: 50,
        live?: false,
        compact?: false
      })

    trimmed_links = preset_links_by_label(trimmed_doc)

    for {label, _query} <- @expected_presets do
      if label == "UDP" do
        assert active_button?(Map.fetch!(trimmed_links, label))
      else
        refute active_button?(Map.fetch!(trimmed_links, label))
      end
    end

    # Live off state
    live_toggle = LazyHTML.query(trimmed_doc, "#netflows-live-toggle")
    assert LazyHTML.attribute(live_toggle, "title") == ["Start live flow refresh"]
    assert has_class?(live_toggle, "sr-ui-btn-outline")
    refute active_button?(live_toggle)

    live_status = LazyHTML.query(trimmed_doc, "#netflows-live-status")
    assert String.trim(LazyHTML.text(live_status)) == "Off"
    assert has_class?(live_status, "sr-ui-badge-ghost")

    # Compact off -> patch turns compact=1 on while preserving the query
    compact_node = Map.fetch!(trimmed_links, "Compact")
    refute active_button?(compact_node)
    assert patch_params(compact_node)["compact"] == "1"
    assert patch_params(compact_node)["q"] == "  in:flows time:last_1h proto:17 sort:bytes_total:desc  "

    # IOC off -> patch appends threat_matched:true
    ioc_off = LazyHTML.query(trimmed_doc, "#netflows-ioc-filter")
    assert Enum.count(ioc_off) == 1
    assert String.trim(LazyHTML.text(ioc_off)) == "IOC matches"
    refute active_button?(ioc_off)
    assert patch_params(ioc_off)["q"] == "in:flows time:last_1h proto:17 sort:bytes_total:desc threat_matched:true"

    # Extra filter tokens (threat_matched + tag) deactivate all 5 presets, activate IOC, and pre-fill tag input.
    filtered_doc =
      render_presets(%{
        srql: %{
          page_path: "/observability/netflows",
          query: ~s(in:flows time:last_1h proto:6 sort:bytes_total:desc threat_matched:true tag:"site:west edge")
        },
        limit: 50,
        view: "all",
        stack_mode: "talkers"
      })

    filtered_links = preset_links_by_label(filtered_doc)

    for {label, _query} <- @expected_presets do
      refute active_button?(Map.fetch!(filtered_links, label))
    end

    ioc_on = LazyHTML.query(filtered_doc, "#netflows-ioc-filter")
    assert active_button?(ioc_on)
    ioc_on_params = patch_params(ioc_on)
    assert ioc_on_params["q"] == ~s(in:flows time:last_1h proto:6 sort:bytes_total:desc tag:"site:west edge")
    assert ioc_on_params["view"] == "all"
    assert ioc_on_params["stack"] == "talkers"

    tag_input = LazyHTML.query(filtered_doc, "form[phx-submit='netflow_prefix_tag_filter'] input[name='tag']")
    assert Enum.count(tag_input) == 1
    assert LazyHTML.attribute(tag_input, "value") == ["site:west edge"]

    # Bare prefix tag and non-default time window deactivate presets and extract the bare tag.
    window_doc =
      render_presets(%{
        srql: %{page_path: "/observability/netflows", query: "in:flows time:last_24h sort:time:desc tag:netbox:tag:iot"},
        limit: 50
      })

    window_links = preset_links_by_label(window_doc)

    for {label, _query} <- @expected_presets do
      refute active_button?(Map.fetch!(window_links, label))
    end

    bare_tag_input = LazyHTML.query(window_doc, "form[phx-submit='netflow_prefix_tag_filter'] input[name='tag']")
    assert LazyHTML.attribute(bare_tag_input, "value") == ["netbox:tag:iot"]
  end

  test "minimal assigns with missing query/page_path render safely and LogLive.Page gates visibility by view and tab" do
    minimal_doc = render_presets(%{srql: %{}, limit: 50})
    minimal_links = preset_links_by_label(minimal_doc)

    for {label, expected_query} <- @expected_presets do
      node = Map.fetch!(minimal_links, label)
      refute active_button?(node)
      params = patch_params(node)
      assert params["q"] == expected_query
      assert params["stack"] == "ports"
      assert params["graph"] == "stacked"
      assert params["view"] == "overview"
      assert params["sankey_prefix"] == "24"
      assert params["geo"] == "dst"
    end

    assert LazyHTML.attribute(
             LazyHTML.query(minimal_doc, "form[phx-submit='netflow_prefix_tag_filter'] input[name='tag']"),
             "value"
           ) == [""]

    all_doc = render_index(%{active_tab: "netflows", netflow_view: "all"})
    assert Enum.count(LazyHTML.query(all_doc, "#netflows-live-toggle")) == 1
    assert Enum.count(LazyHTML.query(all_doc, "#netflows-ioc-filter")) == 1
    assert active_button?(Map.fetch!(preset_links_by_label(all_doc), "Recent"))

    overview_doc = render_index(%{active_tab: "netflows", netflow_view: "overview"})
    assert Enum.empty?(LazyHTML.query(overview_doc, "#netflows-live-toggle"))
    assert Enum.empty?(LazyHTML.query(overview_doc, "#netflows-ioc-filter"))

    logs_doc = render_index(%{active_tab: "logs", netflow_view: "explorer"})
    assert Enum.empty?(LazyHTML.query(logs_doc, "#netflows-live-toggle"))
    assert Enum.empty?(LazyHTML.query(logs_doc, "#netflows-ioc-filter"))
  end

  defp render_index(overrides) do
    (&LogLiveIndex.render/1)
    |> render_component(base_assigns(overrides))
    |> LazyHTML.from_fragment()
  end

  defp render_presets(assigns) do
    (&NetflowPresets.netflow_presets/1)
    |> render_component(assigns)
    |> LazyHTML.from_fragment()
  end

  defp preset_links_by_label(doc) do
    doc
    |> LazyHTML.query("a[data-phx-link='patch']")
    |> Map.new(fn node -> {String.trim(LazyHTML.text(node)), node} end)
  end

  defp patch_params(node) do
    [href] = LazyHTML.attribute(node, "href")
    href |> URI.parse() |> Map.get(:query) |> Kernel.||("") |> URI.decode_query()
  end

  defp active_button?(node), do: has_class?(node, "sr-ui-btn-active")

  defp has_class?(node, class_name) do
    node
    |> LazyHTML.attribute("class")
    |> Enum.join(" ")
    |> String.split()
    |> Enum.member?(class_name)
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
      active_tab: "netflows",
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
        page_path: "/observability/netflows",
        query: "in:flows time:last_1h sort:time:desc",
        pagination: %{}
      }
    })
    |> Map.merge(overrides)
  end
end
