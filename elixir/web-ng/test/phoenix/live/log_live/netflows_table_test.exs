defmodule ServiceRadarWebNGWeb.LogLive.NetflowsTableTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Components.ServicePicker
  alias ServiceRadarWebNGWeb.LogLive.Index, as: LogLiveIndex
  alias ServiceRadarWebNGWeb.LogLive.NetflowsTable

  @moduletag :db_free

  test "LogLive.Index renders rich flow rows through LogLive.Page and LogLive.NetflowsTable" do
    flows = [
      %{
        "time" => "2026-08-30T18:00:00Z",
        "src_endpoint_ip" => "192.0.2.25",
        "src_endpoint_port" => 51_234,
        "dst_endpoint_ip" => "198.51.100.42",
        "dst_endpoint_port" => 443,
        "src_country_iso2" => "US",
        "dst_country_iso2" => "DE",
        "src_as_number" => 64_512,
        "dst_as_number" => 64_513,
        "src_prefix_tags" => ["netbox:tag:edge"],
        "dst_prefix_tags" => ["netbox:tag:upstream"],
        "dst_service_label" => "HTTPS",
        "protocol_num" => 6,
        "protocol_name" => "TCP",
        "flow_source" => "IPFIX",
        "packets_total" => 24,
        "bytes_total" => 8_192
      },
      %{
        "timestamp" => "2026-08-30T18:05:00Z",
        "src_endpoint_ip" => "203.0.113.10",
        "dst_endpoint_ip" => "203.0.113.20",
        "dst_endpoint_port" => nil,
        "protocol_num" => 1,
        "protocol_name" => "ICMP",
        "flow_source" => "NetFlow v5",
        "packets_total" => 12,
        "bytes_total" => 1_024
      }
    ]

    doc =
      render_index(%{
        netflows: flows,
        netflow_view: "explorer",
        netflow_compact?: true,
        netflow_talker_cidr: 24,
        netflow_compare_mode: "previous",
        netflow_geo_side: "src",
        netflow_sankey_prefix: 16,
        netflow_stack_mode: "talkers",
        netflow_graph_mode: "lines",
        limit: 25,
        netflow_rdns_map: %{
          "192.0.2.25" => "src-edge.example.test",
          "198.51.100.42" => "dst-api.example.test"
        },
        netflow_threat_map: %{
          "192.0.2.25" => %{match_count: 3, max_severity: 4, sources: ["feodo", "emerging_threats"]},
          "198.51.100.42" => %{match_count: 1, max_severity: 2, sources: ["urlhaus"]}
        }
      })

    table = LazyHTML.query(doc, "table.sr-ui-table-xs.sr-ui-table-zebra.sr-ui-table-fixed")
    assert Enum.count(table) == 1

    headers =
      table
      |> LazyHTML.query("thead th")
      |> Enum.map(&String.trim(LazyHTML.text(&1)))

    assert headers == ["Time", "Source", "Destination", "Protocol", "Version", "Packets/Bytes", ""]

    rows = LazyHTML.query(table, "tbody tr")
    assert Enum.count(rows) == 2

    row0 = Enum.at(rows, 0)
    row1 = Enum.at(rows, 1)

    row0_time = LazyHTML.query(row0, "time#netflow-row-time-0")
    assert LazyHTML.attribute(row0_time, "data-user-time-iso") == ["2026-08-30T18:00:00Z"]
    assert LazyHTML.attribute(row0_time, "data-user-time-zone") == ["America/Chicago"]
    assert LazyHTML.attribute(row0_time, "data-user-time-style") == ["compact"]

    row1_time = LazyHTML.query(row1, "time#netflow-row-time-1")
    assert LazyHTML.attribute(row1_time, "data-user-time-iso") == ["2026-08-30T18:05:00Z"]

    row0_text = LazyHTML.text(row0)

    for expected <- [
          "192.0.2.25",
          ":51234",
          "src-edge.example.test",
          "AS64512",
          "netbox:tag:edge",
          "198.51.100.42",
          ":443",
          "HTTPS",
          "dst-api.example.test",
          "netbox:tag:upstream",
          "AS64513",
          "24",
          "8.0 KB"
        ] do
      assert row0_text =~ expected
    end

    assert Enum.count(LazyHTML.query(row0, "span[title='US']")) == 1
    assert Enum.count(LazyHTML.query(row0, "span[title='DE']")) == 1
    assert Enum.count(LazyHTML.query(row0, "div[title='src-edge.example.test']")) == 1
    assert Enum.count(LazyHTML.query(row0, "div[title='dst-api.example.test']")) == 1

    assert badge_present?(row0, "sr-ui-badge-success", "TCP")
    assert badge_present?(row0, "sr-ui-badge-success", "IPFIX")
    assert badge_present?(row0, "sr-ui-badge-ghost", "HTTPS")

    src_ioc = LazyHTML.query(row0, "span.sr-ui-badge.sr-ui-badge-error")
    assert Enum.count(src_ioc) == 1
    assert String.trim(LazyHTML.text(src_ioc)) == "IOC"
    assert LazyHTML.attribute(src_ioc, "title") == ["3 IOC matches; severity 4; feodo, emerging_threats"]

    dst_ioc = LazyHTML.query(row0, "span.sr-ui-badge.sr-ui-badge-warning")
    assert Enum.count(dst_ioc) == 1
    assert String.trim(LazyHTML.text(dst_ioc)) == "IOC"
    assert LazyHTML.attribute(dst_ioc, "title") == ["1 IOC match; severity 2; urlhaus"]

    assert Enum.count(LazyHTML.query(row0, "a[phx-click='netflow_open'][phx-value-idx='0']")) == 1
    assert Enum.count(LazyHTML.query(row1, "a[phx-click='netflow_open'][phx-value-idx='1']")) == 1

    src_patch = patch_query_for_link(row0, "192.0.2.25")
    assert src_patch["q"] =~ "src_ip:192.0.2.25"
    assert src_patch["limit"] == "25"
    assert src_patch["compact"] == "1"
    assert src_patch["talker_cidr"] == "24"
    assert src_patch["compare"] == "previous"
    assert src_patch["geo"] == "src"
    assert src_patch["sankey_prefix"] == "16"
    assert src_patch["stack"] == "talkers"
    assert src_patch["graph"] == "lines"
    assert src_patch["view"] == "explorer"

    assert patch_query_for_link(row0, "Filter source")["q"] =~ "src_ip:192.0.2.25"
    assert patch_query_for_link(row0, "Filter destination")["q"] =~ "dst_ip:198.51.100.42"
    assert patch_query_for_link(row0, "Filter port")["q"] =~ "dst_port:443"

    assert badge_present?(row1, "sr-ui-badge-ghost", "ICMP")
    assert badge_present?(row1, "sr-ui-badge-warning", "NetFlow v5")
    assert LazyHTML.text(row1) =~ "1.0 KB"
    refute LazyHTML.text(row1) =~ "Filter port"
  end

  test "threat IOC badges map severity tiers, trimmed IP lookups, empty sources, and non-matches" do
    flows = [
      %{
        "time" => "2026-08-30T18:10:00Z",
        "src_endpoint_ip" => " 192.0.2.50 ",
        "dst_endpoint_ip" => "198.51.100.60",
        "protocol_num" => 17,
        "protocol_name" => "UDP",
        "packets_total" => 5,
        "bytes_total" => 512
      },
      %{
        "src_endpoint_ip" => nil,
        "dst_endpoint_ip" => "203.0.113.70",
        "dst_endpoint_port" => 0,
        "protocol_num" => 6,
        "packets_total" => 1,
        "bytes_total" => 64
      }
    ]

    doc =
      (&NetflowsTable.netflows_table/1)
      |> render_component(%{
        flows: flows,
        threat_map: %{
          "192.0.2.50" => %{match_count: 2, max_severity: 1, sources: ["", nil]},
          "198.51.100.60" => %{match_count: 0, max_severity: 5, sources: ["ignored"]},
          "203.0.113.70" => %{match_count: 1, max_severity: 5, sources: "abusech"}
        },
        base_path: "/observability/netflows",
        query: "in:flows time:last_1h",
        limit: 50,
        timezone: "Etc/UTC"
      })
      |> LazyHTML.from_fragment()

    rows = LazyHTML.query(doc, "tbody tr")
    assert Enum.count(rows) == 2

    row0 = Enum.at(rows, 0)
    row1 = Enum.at(rows, 1)

    row0_src_cell = row0 |> LazyHTML.query("td") |> Enum.at(1)
    row0_dst_cell = row0 |> LazyHTML.query("td") |> Enum.at(2)

    info_ioc = LazyHTML.query(row0_src_cell, "span.sr-ui-badge.sr-ui-badge-info")
    assert Enum.count(info_ioc) == 1
    assert String.trim(LazyHTML.text(info_ioc)) == "IOC"
    assert LazyHTML.attribute(info_ioc, "title") == ["2 IOC matches; severity 1; unknown source"]
    assert Enum.empty?(LazyHTML.query(row0_dst_cell, "span.sr-ui-badge[title]"))

    row1_src_cell = row1 |> LazyHTML.query("td") |> Enum.at(1)
    row1_dst_cell = row1 |> LazyHTML.query("td") |> Enum.at(2)

    error_ioc = LazyHTML.query(row1_dst_cell, "span.sr-ui-badge.sr-ui-badge-error")
    assert Enum.count(error_ioc) == 1
    assert String.trim(LazyHTML.text(error_ioc)) == "IOC"
    assert LazyHTML.attribute(error_ioc, "title") == ["1 IOC match; severity 5; abusech"]
    assert Enum.empty?(LazyHTML.query(row1_src_cell, "span.sr-ui-badge[title]"))

    # Missing timestamp falls back to em dash without a UserTime <time> tag.
    assert Enum.empty?(LazyHTML.query(row1, "time#netflow-row-time-1"))
    assert row1 |> LazyHTML.query("td") |> Enum.at(0) |> LazyHTML.text() |> String.trim() == "—"

    # Non-present source IP renders in a plain span rather than a patch link, and port 0 hides Filter port.
    assert Enum.empty?(LazyHTML.query(row1_src_cell, "a"))
    assert String.trim(LazyHTML.text(LazyHTML.query(row1_src_cell, "span.truncate"))) == "—"
    refute LazyHTML.text(row1) =~ "Filter port"
  end

  test "empty flows state and default attrs render directly and obey Page view gating" do
    empty_doc =
      (&NetflowsTable.netflows_table/1)
      |> render_component(%{
        base_path: "/observability/netflows",
        query: "in:flows time:last_1h",
        limit: 50,
        timezone: "Etc/UTC"
      })
      |> LazyHTML.from_fragment()

    assert Enum.count(LazyHTML.query(empty_doc, "table.sr-ui-table-sm")) == 1
    assert Enum.empty?(LazyHTML.query(empty_doc, "tbody tr"))
    assert LazyHTML.text(empty_doc) =~ "No network flows found. Generate some NetFlow data to see it here!"

    overview_doc =
      render_index(%{
        netflow_view: "overview",
        netflows: [%{"src_endpoint_ip" => "192.0.2.1", "dst_endpoint_ip" => "198.51.100.1"}]
      })

    assert Enum.empty?(LazyHTML.query(overview_doc, "table thead th"))

    all_doc =
      render_index(%{
        netflow_view: "all",
        netflows: [%{"src_endpoint_ip" => "192.0.2.1", "dst_endpoint_ip" => "198.51.100.1"}]
      })

    assert Enum.count(LazyHTML.query(all_doc, "table.sr-ui-table-sm tbody tr")) == 1
    assert patch_query_for_link(all_doc, "192.0.2.1")["stack"] == "ports"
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

  defp patch_query_for_link(doc, label) do
    href =
      doc
      |> LazyHTML.query("a[data-phx-link='patch']")
      |> Enum.find(fn node -> String.trim(LazyHTML.text(node)) == label end)
      |> then(fn node ->
        assert node, "expected patch link labeled #{inspect(label)}"
        node |> LazyHTML.attribute("href") |> List.first()
      end)

    href |> URI.parse() |> Map.get(:query) |> Kernel.||("") |> URI.decode_query()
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
