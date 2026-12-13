defmodule ServiceRadarWebNGWeb.LogLive.NetflowSummaryPanelTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest
  import ServiceRadarWebNGWeb.LogLive.NetflowChartRangeSupport

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Components.ServicePicker
  alias ServiceRadarWebNGWeb.LogLive.Index, as: LogLiveIndex
  alias ServiceRadarWebNGWeb.LogLive.NetflowSummaryPanel
  alias ServiceRadarWebNGWeb.LogLive.NetflowSummaryTopology

  @moduletag :db_free

  test "overview view renders summary KPIs, protocol donut, and filter patch URLs" do
    doc =
      render_index(%{
        netflow_view: "overview",
        netflow_graph_mode: "lines",
        netflow_timeseries: %{bucket_seconds: 300, points: points()},
        netflow_summary: %{
          total: 4_200,
          tcp: 3_000,
          udp: 1_100,
          other: 100,
          total_bytes: 2_621_440,
          total_packets: 1_500_000,
          avg_bps: 2_500_000.0,
          avg_pps: 1_500.0,
          window_seconds: 3600
        },
        srql: %{
          enabled: true,
          page_path: "/observability/netflows",
          query: "in:flows time:last_1h proto:6 direction:inbound sort:time:desc",
          pagination: %{}
        }
      })

    text = LazyHTML.text(doc)
    assert text =~ "Total Flows"
    assert text =~ "4200"
    assert text =~ "2.5 MB"
    assert text =~ "2.5 Mbps"
    assert text =~ "1.5 Kpps"
    assert text =~ "1.5M"
    assert text =~ "TCP 3k"
    assert text =~ "UDP 1.1k"
    assert text =~ "Other: 100"

    assert length(Enum.to_list(LazyHTML.query(doc, "svg[viewBox='0 0 40 40'] circle"))) == 4

    hrefs = patch_hrefs(doc)
    assert has_patch_params?(hrefs, %{"view" => "overview", "graph" => "lines"}, "proto:6")
    assert has_patch_params?(hrefs, %{"view" => "overview", "graph" => "lines"}, "proto:17")
    assert has_patch_params?(hrefs, %{"view" => "overview"}, "direction:outbound")
    assert has_patch_params?(hrefs, %{"view" => "overview"}, "direction:internal")
    assert has_patch_params?(hrefs, %{"view" => "overview"}, "direction:external")

    # Overview hides traffic compare, talkers icicle, topology, and explorer panels.
    assert Enum.empty?(LazyHTML.query(doc, "#netflow-talkers-icicle"))
    assert Enum.empty?(LazyHTML.query(doc, "[phx-hook='NetflowSankeyChart']"))
    refute text =~ "Previous Window"
    refute text =~ "Detailed flow rows are shown below"

    # Zero-flow boundary renders the donut without dividing by zero.
    empty_doc =
      render_index(%{
        netflow_view: "overview",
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
        }
      })

    assert length(Enum.to_list(LazyHTML.query(empty_doc, "svg[viewBox='0 0 40 40'] circle"))) == 4
    assert LazyHTML.text(empty_doc) =~ "TCP 0"
  end

  test "traffic view renders stacked100 normalization, view/graph patch links, and gated compare controls" do
    stacked100_doc =
      render_index(%{
        netflow_view: "traffic",
        netflow_graph_mode: "stacked100",
        netflow_stack_mode: "talkers",
        netflow_timeseries: %{bucket_seconds: 300, points: points()},
        netflow_timeseries_stacked: %{
          bucket_seconds: 300,
          keys: ["web", "db"],
          points: [
            %{"t" => "2026-08-27T10:00:00Z", "web" => 10, "db" => 30},
            %{"t" => "2026-08-27T10:05:00Z", "web" => 0, "db" => 0}
          ]
        }
      })

    top_stacked = LazyHTML.query(stacked100_doc, "#netflow-top-stacked")
    assert one?(top_stacked)

    assert decode_attribute(top_stacked, "data-points") == [
             %{"t" => "2026-08-27T10:00:00Z", "web" => 25.0, "db" => 75.0},
             %{"t" => "2026-08-27T10:05:00Z", "web" => 0, "db" => 0}
           ]

    hrefs = patch_hrefs(stacked100_doc)
    assert has_patch_params?(hrefs, %{"view" => "talkers", "graph" => "stacked100"})
    assert has_patch_params?(hrefs, %{"view" => "topology", "graph" => "sankey"})
    assert has_patch_params?(hrefs, %{"view" => "traffic", "stack" => "ports"})
    assert has_patch_params?(hrefs, %{"view" => "traffic", "stack" => "talkers"})

    # Compare panel is hidden in stacked/stacked100 modes.
    refute LazyHTML.text(stacked100_doc) =~ "Previous Window"

    lines_doc =
      render_index(%{
        netflow_view: "traffic",
        netflow_graph_mode: "lines",
        netflow_compare_mode: "yesterday",
        netflow_timeseries: %{bucket_seconds: 300, points: points()}
      })

    lines_hrefs = patch_hrefs(lines_doc)
    assert LazyHTML.text(lines_doc) =~ "Previous Window"
    assert has_patch_params?(lines_hrefs, %{"view" => "traffic", "graph" => "lines", "compare" => "previous"})
    assert has_patch_params?(lines_hrefs, %{"view" => "traffic", "graph" => "lines", "compare" => "yesterday"})

    assert Enum.any?(lines_hrefs, fn href ->
             query_params(href)["compare"] == nil and query_params(href)["graph"] == "lines"
           end)
  end

  test "talkers view renders icicle hook, CIDR filter links, rDNS hostnames, ports, and empty states" do
    edges_json = Jason.encode!([%{src: "192.0.2.0/24", mid: "HTTPS:443", dst: "198.51.100.0/24", bytes: 4096}])

    host_doc =
      render_index(%{
        netflow_view: "talkers",
        netflow_talker_cidr: nil,
        netflow_sankey_edges_json: edges_json,
        netflow_top_talkers: [%{ip: "192.0.2.10", bytes: 1_572_864}],
        netflow_top_ports: [%{port: 443, bytes: 2048}, %{port: 54_321, bytes: 512}],
        netflow_rdns_map: %{"192.0.2.10" => "edge-gw.example.test"}
      })

    icicle = LazyHTML.query(host_doc, "#netflow-talkers-icicle")
    assert one?(icicle)
    assert LazyHTML.attribute(icicle, "phx-hook") == ["NetflowTalkersIcicle"]
    assert LazyHTML.attribute(icicle, "phx-update") == ["ignore"]
    assert LazyHTML.attribute(icicle, "data-edges") == [edges_json]

    host_text = LazyHTML.text(host_doc)
    assert host_text =~ "192.0.2.10"
    assert host_text =~ "edge-gw.example.test"
    assert host_text =~ "1.5 MB"
    assert host_text =~ "HTTPS"
    assert host_text =~ "Destination port · HTTPS"

    host_hrefs = patch_hrefs(host_doc)
    assert has_patch_params?(host_hrefs, %{"view" => "talkers"}, "src_ip:192.0.2.10")
    assert has_patch_params?(host_hrefs, %{"view" => "talkers"}, "dst_port:443")
    assert has_patch_params?(host_hrefs, %{"view" => "talkers", "talker_cidr" => "24"})
    assert has_patch_params?(host_hrefs, %{"view" => "talkers", "talker_cidr" => "16"})

    cidr_doc =
      render_index(%{
        netflow_view: "talkers",
        netflow_talker_cidr: 24,
        netflow_top_talkers: [%{ip: "192.0.2.0/24", bytes: 4096}],
        netflow_top_ports: []
      })

    cidr_hrefs = patch_hrefs(cidr_doc)
    assert has_patch_params?(cidr_hrefs, %{"view" => "talkers", "talker_cidr" => "24"}, "src_ip:192.0.2.%")
    assert LazyHTML.text(cidr_doc) =~ "No port stats for this window."

    empty_doc = render_index(%{netflow_view: "talkers", netflow_top_talkers: [], netflow_top_ports: []})
    assert LazyHTML.text(empty_doc) =~ "No talker stats for this window."
  end

  test "topology view renders Sankey, reset filter URLs, and bounded GeoIP heatmap" do
    edges = [%{src: "192.0.2.0/24", mid: "HTTPS:443", dst: "198.51.100.0/24", bytes: 4096}]
    edges_json = Jason.encode!(edges)

    heatmap_rows =
      [:invalid_entry | Enum.map(1..55, fn idx -> %{country: "C#{idx}", bytes: idx * 100} end)]

    doc =
      render_index(%{
        netflow_view: "topology",
        netflow_geo_side: "src",
        netflow_sankey_prefix: 16,
        netflow_sankey: %{edges: edges, sources: [], mids: [], dests: []},
        netflow_sankey_edges_json: edges_json,
        netflow_geo_heatmap: heatmap_rows,
        srql: %{
          enabled: true,
          page_path: "/observability/netflows",
          query:
            "in:flows time:last_1h src_cidr:192.0.2.0/24 dst_cidr:198.51.100.0/24 dst_port:443 src_country_iso2:CA dst_country_iso2:US sort:time:desc",
          pagination: %{}
        }
      })

    sankey = LazyHTML.query(doc, "#netflow-sankey-16")
    assert one?(sankey)
    assert LazyHTML.attribute(sankey, "phx-hook") == ["NetflowSankeyChart"]
    assert LazyHTML.attribute(sankey, "data-edges") == [edges_json]
    refute LazyHTML.text(doc) =~ "No Sankey edges in this window."

    geo_buttons = LazyHTML.query(doc, "button[phx-click='netflow_geo_click']")
    assert length(Enum.to_list(geo_buttons)) == 48
    assert geo_buttons |> LazyHTML.attribute("phx-value-country") |> List.first() == "C1"

    assert NetflowSummaryTopology.netflow_heat_alpha(100, 100) == 0.73
    assert NetflowSummaryTopology.netflow_heat_alpha(0, 100) == 0.08
    assert NetflowSummaryTopology.netflow_heat_alpha(50, 0) == 0.08
    assert NetflowSummaryTopology.netflow_heat_alpha(nil, 100) == 0.08

    hrefs = patch_hrefs(doc)
    assert has_patch_params?(hrefs, %{"view" => "topology", "geo" => "dst"})
    assert has_patch_params?(hrefs, %{"view" => "topology", "sankey_prefix" => "24"})

    # Reset Edge Filter strips src_cidr, dst_cidr, dst_port while keeping country filters.
    assert Enum.any?(hrefs, fn href ->
             q = query_params(href)["q"] || ""

             q =~ "time:last_1h" and q =~ "src_country_iso2:CA" and q =~ "dst_country_iso2:US" and
               not String.contains?(q, "src_cidr:") and not String.contains?(q, "dst_cidr:") and
               not String.contains?(q, "dst_port:")
           end)

    # Reset Topology strips all 5 topology filters while keeping time:last_1h.
    assert Enum.any?(hrefs, fn href ->
             q = query_params(href)["q"] || ""

             q =~ "time:last_1h" and not String.contains?(q, "src_cidr:") and
               not String.contains?(q, "dst_cidr:") and not String.contains?(q, "dst_port:") and
               not String.contains?(q, "src_country_iso2:") and
               not String.contains?(q, "dst_country_iso2:")
           end)

    empty_doc =
      render_index(%{
        netflow_view: "topology",
        netflow_sankey_prefix: 24,
        netflow_sankey: %{edges: [], sources: [], mids: [], dests: []},
        netflow_geo_heatmap: []
      })

    assert LazyHTML.text(empty_doc) =~ "No Sankey edges in this window."
    assert LazyHTML.text(empty_doc) =~ "No GeoIP samples in this window."
  end

  test "explorer view and direct hand-built assigns call handle missing optional keys safely" do
    explorer_doc = render_index(%{netflow_view: "explorer"})
    explorer_text = LazyHTML.text(explorer_doc)

    assert explorer_text =~ "Flow Explorer"
    assert explorer_text =~ "Detailed flow rows are shown below in the table."
    refute explorer_text =~ "Total Flows"
    refute explorer_text =~ "Traffic Over Time"

    # Direct invocation with a hand-built map missing sankey_prefix, stack_mode, and sankey JSON.
    direct_html =
      %{
        __changed__: nil,
        summary: %{total: 5, tcp: 3, udp: 2, other: 0, total_bytes: 1024},
        top_talkers: [],
        top_ports: [],
        rdns_map: %{},
        timeseries: %{bucket_seconds: 300, points: []},
        timeseries_compare: %{bucket_seconds: 300, points: []},
        timeseries_stacked: %{bucket_seconds: 300, keys: [], points: []},
        protocol_activity: %{bucket_seconds: 300, keys: [], points: [], colors: %{}},
        app_activity: %{bucket_seconds: 300, keys: [], points: [], colors: %{}},
        geo_heatmap: [],
        geo_side: "dst",
        sankey: %{edges: [], sources: [], mids: [], dests: []},
        compare_mode: "off",
        graph_mode: "stacked",
        base_path: "/observability/netflows",
        query: "in:flows time:last_1h",
        limit: 50,
        compact?: false,
        talker_cidr: nil,
        view: "topology",
        timezone: "Etc/UTC"
      }
      |> NetflowSummaryPanel.netflow_summary()
      |> Phoenix.HTML.Safe.to_iodata()
      |> IO.iodata_to_binary()
      |> LazyHTML.from_fragment()

    sankey = LazyHTML.query(direct_html, "#netflow-sankey-24")
    assert one?(sankey)
    assert LazyHTML.attribute(sankey, "data-edges") == ["[]"]
    assert has_patch_params?(patch_hrefs(direct_html), %{"stack" => "ports", "sankey_prefix" => "24"})
  end

  defp render_index(overrides) do
    (&LogLiveIndex.render/1)
    |> render_component(log_live_netflows_assigns(overrides))
    |> LazyHTML.from_fragment()
  end

  defp patch_hrefs(doc) do
    doc
    |> LazyHTML.query("a[data-phx-link='patch']")
    |> LazyHTML.attribute("href")
  end

  defp query_params(href) do
    href
    |> URI.parse()
    |> Map.get(:query)
    |> Kernel.||("")
    |> URI.decode_query()
  end

  defp has_patch_params?(hrefs, expected_params, query_substring \\ nil) do
    Enum.any?(hrefs, fn href ->
      params = query_params(href)

      String.starts_with?(href, "/observability/netflows?") and
        Enum.all?(expected_params, fn {k, v} -> Map.get(params, k) == v end) and
        (is_nil(query_substring) or String.contains?(Map.get(params, "q", ""), query_substring))
    end)
  end

  defp log_live_netflows_assigns(overrides) do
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
      trace_latency: %{avg_duration_ms: 0.0, p95_duration_ms: 0.0, service_count: 0, sample_size: 0},
      metrics_stats: %{total: 0, slow: 0, error: 0, ok: 0},
      metrics_view: "samples",
      otlp_selected_metric: nil,
      logs_rollup_status: %{available?: true},
      trace_rollup_status: %{available?: true},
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
      netflow_view: "overview",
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
