defmodule ServiceRadarWebNGWeb.LogLive.NetflowDetailsModalTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Components.ServicePicker
  alias ServiceRadarWebNGWeb.LogLive.Index, as: LogLiveIndex
  alias ServiceRadarWebNGWeb.LogLive.NetflowDetailsModal

  @moduletag :db_free

  test "LogLive.Index renders the full attributed TCP NetFlow details modal across split modules" do
    flow = rich_tcp_flow()

    doc =
      render_index(%{
        netflows: [flow],
        selected_netflow: flow,
        netflow_context: rich_context(),
        netflow_arin_lookup: %{
          asn: 64_512,
          data: %{
            source: "RDAP (RIPE)",
            handle: "AS64512",
            name: "EXAMPLE-TRANSIT",
            org_name: "Example Transit LLC",
            country: "DE",
            range: "64512 - 64512",
            registration_date: "2020-01-15",
            update_date: "2025-06-01",
            rdap_ref: "https://rdap.example.test/autnum/64512",
            ref: "https://whois.example.test/as64512"
          }
        }
      })

    dialog = LazyHTML.query(doc, "dialog#observability-netflow-details-modal")
    assert Enum.count(dialog) == 1
    assert LazyHTML.attribute(dialog, "phx-hook") == ["DialogTopLayer"]
    assert LazyHTML.attribute(dialog, "data-cancel") == ["netflow_close"]
    assert LazyHTML.attribute(dialog, "phx-window-keydown") == ["netflow_close"]
    assert LazyHTML.attribute(dialog, "phx-key") == ["escape"]
    assert Enum.count(LazyHTML.query(dialog, "button[phx-click='netflow_close'][aria-label='Close']")) == 1

    time_el = LazyHTML.query(dialog, "time#netflow-flow-detail-time")
    assert LazyHTML.attribute(time_el, "data-user-time-iso") == ["2026-08-30T18:00:00Z"]
    assert LazyHTML.attribute(time_el, "data-user-time-zone") == ["America/Chicago"]
    assert LazyHTML.attribute(time_el, "data-user-time-style") == ["full"]

    modal_text = LazyHTML.text(dialog)

    for expected <- [
          "192.0.2.25:51234",
          "198.51.100.42:443",
          "US",
          "United States",
          "DE",
          "Germany",
          "HTTPS",
          "Example Hosting North",
          "Sample Cloud Edge",
          "netbox:tag:edge",
          "netbox:tag:upstream",
          "direction:",
          "egress",
          "24",
          "8.0 KB",
          "Tip: click markers for details.",
          "envoy #42420",
          "agent-alpha-01",
          "(lab-partition-a)",
          "1001",
          "containerd://0123456789abcdef",
          "edge-ingress/gateway-proxy-7c8d9",
          "/usr/local/bin/envoy --config-path /etc/envoy/envoy.yaml",
          "edge-ingress/gateway-public",
          "Austin, Texas, United States",
          "AS64512",
          "Example Transit LLC",
          "Frankfurt, Hesse, Germany",
          "AS64513",
          "Sample Backbone GmbH",
          "3 indicators",
          "1 indicators",
          "47 unique ports",
          "4.0 MB vs baseline 512.0 KB",
          "ASN WHOIS / RDAP lookup",
          "Click any AS number above to load RIR WHOIS / RDAP details (ARIN, RIPE, APNIC, LACNIC, AFRINIC).",
          "RDAP (RIPE)",
          "AS64512 - EXAMPLE-TRANSIT",
          "org: Example Transit LLC",
          "country: DE",
          "range: 64512 - 64512",
          "registered: 2020-01-15",
          "updated: 2025-06-01",
          "https://rdap.example.test/autnum/64512",
          "src-edge.example.test",
          "dst-api.example.test",
          "BGP Routing",
          "AS Path (3 hops)",
          "NO_EXPORT",
          "64512:100"
        ] do
      assert modal_text =~ expected
    end

    assert filter_button_value(dialog, "src_ip") == ["192.0.2.25"]
    assert filter_button_value(dialog, "dst_ip") == ["198.51.100.42"]
    assert filter_button_value(dialog, "dst_port") == ["443"]

    assert badge_present?(dialog, "sr-ui-badge-success", "TCP")
    assert badge_present?(dialog, "sr-ui-badge-success", "IPFIX")
    assert badge_present?(dialog, "sr-ui-badge-success", "attributed")
    assert badge_present?(dialog, "sr-ui-badge-warning", "match")
    assert badge_present?(dialog, "sr-ui-badge-error", "flagged")
    assert badge_present?(dialog, "sr-ui-badge-error", "anomalous")

    active_flags =
      dialog
      |> LazyHTML.query("span.border-sr-brand")
      |> Enum.map(&String.trim(LazyHTML.text(&1)))

    assert active_flags == ["ACK", "SYN"]
    assert Enum.count(LazyHTML.query(dialog, "span[data-tip^='SYN:']")) == 1
    assert Enum.count(LazyHTML.query(dialog, "span[data-tip^='ACK:']")) == 1
    refute modal_text =~ "raw mask:"

    map = LazyHTML.query(dialog, "[phx-hook='MapboxFlowMap']")
    assert Enum.count(map) == 1
    assert LazyHTML.attribute(map, "phx-update") == ["ignore"]
    assert LazyHTML.attribute(map, "data-enabled") == ["true"]
    assert LazyHTML.attribute(map, "data-access-token") == ["pk.synthetic-test-token"]
    assert map |> LazyHTML.attribute("data-markers") |> List.first() |> Jason.decode!() |> length() == 2

    assert Enum.count(LazyHTML.query(dialog, "a[href^='/observability/flows/attributed?']")) == 1

    asn_buttons = LazyHTML.query(dialog, "button[phx-click='netflow_lookup_asn']")

    assert LazyHTML.attribute(asn_buttons, "phx-value-asn") == [
             "64512",
             "64513",
             "64512",
             "64513",
             "64512",
             "64513",
             "64514"
           ]

    assert Enum.count(LazyHTML.query(dialog, "button[phx-value-asn='64512'].text-sr-brand")) == 3
    assert Enum.count(LazyHTML.query(dialog, "button[phx-value-asn='64512'][aria-pressed='true']")) == 3
    assert Enum.count(LazyHTML.query(dialog, "button[phx-value-asn='64513'][aria-pressed='false']")) == 3

    assert LazyHTML.attribute(LazyHTML.query(dialog, "a[href='https://whois.example.test/as64512']"), "target") == [
             "_blank"
           ]
  end

  test "Flow Explorer table and modal both render moved protocol and flow-source badges across variants" do
    flows = [
      flow_variant(6, "tcp", "IPFIX", "192.0.2.10", 443),
      flow_variant(17, "udp", "NetFlow v9", "192.0.2.11", 53),
      flow_variant(1, "icmp", "NetFlow v5", "192.0.2.12", nil),
      flow_variant(47, "gre", "sFlow v5", "192.0.2.13", nil),
      flow_variant("ESP", nil, "CustomFlow", "192.0.2.14", nil),
      flow_variant(nil, nil, nil, "192.0.2.15", nil)
    ]

    doc = render_index(%{netflows: flows, selected_netflow: Enum.at(flows, 3)})

    table = LazyHTML.query(doc, "table")
    assert Enum.count(table) == 1

    for {variant, label} <- [
          {"sr-ui-badge-success", "TCP"},
          {"sr-ui-badge-info", "UDP"},
          {"sr-ui-badge-ghost", "ICMP"},
          {"sr-ui-badge-ghost", "GRE"},
          {"sr-ui-badge-ghost", "ESP"},
          {"sr-ui-badge-ghost", "Unknown"},
          {"sr-ui-badge-success", "IPFIX"},
          {"sr-ui-badge-info", "NetFlow v9"},
          {"sr-ui-badge-warning", "NetFlow v5"},
          {"sr-ui-badge-primary", "sFlow v5"},
          {"sr-ui-badge-ghost", "CustomFlow"}
        ] do
      assert badge_present?(table, variant, label)
    end

    dialog = LazyHTML.query(doc, "dialog#observability-netflow-details-modal")
    assert badge_present?(dialog, "sr-ui-badge-ghost", "GRE")
    assert badge_present?(dialog, "sr-ui-badge-primary", "sFlow v5")
  end

  test "modal handles unattributed UDP fallback, raw TCP flag mask, empty Mapbox markers, and ARIN error" do
    udp_flow = %{
      "time" => "2026-08-30T18:05:00Z",
      "src_endpoint_ip" => "192.0.2.30",
      "src_endpoint_port" => 54_321,
      "dst_endpoint_ip" => "198.51.100.99",
      "dst_endpoint_port" => nil,
      "protocol_num" => 17,
      "protocol_name" => "udp",
      "packets_total" => 4,
      "bytes_total" => 512,
      "attribution_status" => "unmatched"
    }

    udp_doc =
      render_index(%{
        netflows: [udp_flow],
        selected_netflow: udp_flow,
        netflow_context: %{
          mapbox: %{enabled: false, access_token: ""},
          src_rdns: %{status: "error", hostname: "stale.example.test"}
        },
        netflow_arin_lookup: %{asn: 64_512, error: "ASN not found in ARIN, RIPE, or RDAP registries."}
      })

    dialog = LazyHTML.query(udp_doc, "dialog#observability-netflow-details-modal")
    text = LazyHTML.text(dialog)

    assert badge_present?(dialog, "sr-ui-badge-info", "UDP")
    assert badge_present?(dialog, "sr-ui-badge-ghost", "Unknown")
    assert badge_present?(dialog, "sr-ui-badge-ghost", "no match")
    assert badge_present?(dialog, "sr-ui-badge-ghost", "none")
    assert badge_present?(dialog, "sr-ui-badge-ghost", "not flagged")
    assert text =~ "No process context is attached to this flow row."
    assert text =~ "Mapbox is disabled or missing an access token."
    assert text =~ "ASN not found in ARIN, RIPE, or RDAP registries."
    assert Enum.empty?(LazyHTML.query(dialog, "a[href^='/observability/flows/attributed?']"))

    assert filter_button_value(dialog, "src_ip") == ["192.0.2.30"]
    assert filter_button_value(dialog, "dst_ip") == ["198.51.100.99"]
    assert filter_button_value(dialog, "dst_port") == []

    refute text =~ "TCP Flags"
    refute text =~ "Port anomaly"
    refute text =~ "BGP Routing"
    refute text =~ "stale.example.test"

    raw_tcp_flow = %{
      "time" => "2026-08-30T18:06:00Z",
      "src_endpoint_ip" => "192.0.2.40",
      "dst_endpoint_ip" => "198.51.100.40",
      "protocol_num" => 6,
      "tcp_flags" => 2,
      "tcp_flags_labels" => "not-a-list",
      "packets_total" => 1,
      "bytes_total" => 64
    }

    raw_doc =
      render_index(%{
        netflows: [raw_tcp_flow],
        selected_netflow: raw_tcp_flow,
        netflow_context: %{mapbox: %{enabled: true, access_token: "pk.synthetic-empty"}}
      })

    raw_dialog = LazyHTML.query(raw_doc, "dialog#observability-netflow-details-modal")
    raw_text = LazyHTML.text(raw_dialog)

    assert raw_text =~ "TCP Flags"
    assert raw_text =~ "raw mask: 2"
    assert Enum.empty?(LazyHTML.query(raw_dialog, "span.border-sr-brand"))
    assert raw_text =~ "No GeoIP coordinates available for this flow yet (showing default map)."
  end

  test "direct NetflowDetailsModal invocation applies defaults and renders timestamp fallback" do
    doc =
      (&NetflowDetailsModal.netflow_details_modal/1)
      |> render_component(%{
        flow: %{
          "src_endpoint_ip" => "203.0.113.5",
          "dst_endpoint_ip" => "203.0.113.6",
          "protocol_num" => 1,
          "packets_total" => 2,
          "bytes_total" => 128
        },
        base_path: "/observability/netflows",
        query: "in:flows time:last_1h",
        limit: 50,
        timezone: "Etc/UTC"
      })
      |> LazyHTML.from_fragment()

    dialog = LazyHTML.query(doc, "dialog#observability-netflow-details-modal")
    assert Enum.count(dialog) == 1
    assert Enum.empty?(LazyHTML.query(dialog, "time#netflow-flow-detail-time"))
    assert String.trim(LazyHTML.text(LazyHTML.query(dialog, ".font-mono span"))) =~ "—"
    assert badge_present?(dialog, "sr-ui-badge-ghost", "ICMP")
    assert LazyHTML.text(dialog) =~ "203.0.113.5"
    assert LazyHTML.text(dialog) =~ "203.0.113.6"
  end

  test "GeoIP / ASN source and dest ASNs are clickable even when ipinfo.io/lite is missing" do
    flow = %{
      "time" => "2026-08-30T18:10:00Z",
      "src_endpoint_ip" => "192.0.2.50",
      "dst_endpoint_ip" => "198.51.100.51",
      "protocol_num" => 6,
      "packets_total" => 3,
      "bytes_total" => 256
    }

    doc =
      render_index(%{
        netflows: [flow],
        selected_netflow: flow,
        netflow_context: %{
          src_geo: %{
            country_iso2: "US",
            country_name: "United States",
            city: "Austin",
            region: "Texas",
            asn: 64_515,
            as_org: "Example Origin US"
          },
          dst_geo: %{
            country_iso2: "DE",
            country_name: "Germany",
            city: "Berlin",
            region: "Berlin",
            asn: 64_516,
            as_org: "Example Dest DE"
          },
          src_ipinfo: nil,
          dst_ipinfo: nil
        },
        netflow_arin_lookup: %{asn: 64_516, loading: true, data: nil, error: nil}
      })

    dialog = LazyHTML.query(doc, "dialog#observability-netflow-details-modal")
    asn_buttons = LazyHTML.query(dialog, "button[type='button'][phx-click='netflow_lookup_asn']")

    assert LazyHTML.attribute(asn_buttons, "phx-value-asn") == ["64515", "64516"]
    assert LazyHTML.attribute(asn_buttons, "phx-value-rir-hint") == ["arin", "ripe"]
    assert Enum.count(LazyHTML.query(dialog, "button[phx-value-asn='64516'].text-sr-brand[aria-pressed='true']")) == 1
    assert LazyHTML.text(dialog) =~ "Loading WHOIS / RDAP details for AS64516..."
  end

  defp render_index(overrides) do
    (&LogLiveIndex.render/1)
    |> render_component(log_live_netflows_assigns(overrides))
    |> LazyHTML.from_fragment()
  end

  defp filter_button_value(doc, field) do
    doc
    |> LazyHTML.query("button[phx-click='netflow_modal_filter'][phx-value-field='#{field}']")
    |> LazyHTML.attribute("phx-value-filter")
  end

  defp badge_present?(doc, variant_class, expected_label) do
    doc
    |> LazyHTML.query("span.sr-ui-badge.#{variant_class}")
    |> Enum.any?(fn node -> String.trim(LazyHTML.text(node)) == expected_label end)
  end

  defp flow_variant(protocol_num, protocol_name, flow_source, src_ip, dst_port) do
    %{
      "time" => "2026-08-30T18:00:00Z",
      "src_endpoint_ip" => src_ip,
      "src_endpoint_port" => 50_000,
      "dst_endpoint_ip" => "198.51.100.10",
      "dst_endpoint_port" => dst_port,
      "protocol_num" => protocol_num,
      "protocol_name" => protocol_name,
      "flow_source" => flow_source,
      "packets_total" => 5,
      "bytes_total" => 1024
    }
  end

  defp rich_tcp_flow do
    %{
      "time" => "2026-08-30T18:00:00Z",
      "src_endpoint_ip" => "192.0.2.25",
      "src_endpoint_port" => 51_234,
      "dst_endpoint_ip" => "198.51.100.42",
      "dst_endpoint_port" => 443,
      "src_country_iso2" => "US",
      "dst_country_iso2" => "DE",
      "protocol_num" => 6,
      "protocol_name" => "TCP",
      "tcp_flags" => 18,
      "tcp_flags_labels" => ["SYN", "ACK"],
      "packets_total" => 24,
      "bytes_total" => 8_192,
      "direction_label" => "egress",
      "dst_service_label" => "HTTPS",
      "src_hosting_provider" => "Example Hosting North",
      "dst_hosting_provider" => "Sample Cloud Edge",
      "src_prefix_tags" => ["netbox:tag:edge"],
      "dst_prefix_tags" => ["netbox:tag:upstream"],
      "flow_source" => "IPFIX",
      "partition" => "lab-partition-a",
      "agent_id" => "agent-alpha-01",
      "pid" => 42_420,
      "uid" => 1001,
      "comm" => "envoy",
      "cmdline" => "/usr/local/bin/envoy --config-path /etc/envoy/envoy.yaml",
      "container_id" => "containerd://0123456789abcdef",
      "workload_identity" => %{"pod_namespace" => "edge-ingress", "pod_name" => "gateway-proxy-7c8d9"},
      "public_endpoint" => %{"service_name" => "gateway-public", "namespace" => "edge-ingress"},
      "as_path" => [64_512, 64_513, 64_514],
      "bgp_communities" => [0xFFFFFF01, Bitwise.bsl(64_512, 16) + 100],
      "attribution_status" => "attributed"
    }
  end

  defp rich_context do
    %{
      mapbox: %{enabled: true, access_token: "pk.synthetic-test-token"},
      src_geo: %{
        country_iso2: "US",
        country_name: "United States",
        city: "Austin",
        region: "Texas",
        asn: 64_512,
        as_org: "Example Transit LLC",
        latitude: 30.26,
        longitude: -97.74
      },
      dst_geo: %{
        country_iso2: "DE",
        country_name: "Germany",
        city: "Frankfurt",
        region: "Hesse",
        asn: 64_513,
        as_org: "Sample Backbone GmbH",
        latitude: 50.11,
        longitude: 8.68
      },
      src_threat: %{match_count: 3},
      dst_threat: %{match_count: 1},
      src_port_scan: %{unique_ports: 47},
      dst_port_anomaly: %{current_bytes: 4_194_304, baseline_bytes: 524_288},
      src_ipinfo: %{city: "Austin", region: "TX", country_code: "US", as_number: 64_512, as_name: "Example Transit"},
      dst_ipinfo: %{city: "Frankfurt", region: "HE", country_code: "DE", as_number: 64_513, as_name: "Sample Backbone"},
      src_rdns: %{status: "ok", hostname: "src-edge.example.test"},
      dst_rdns: %{status: "ok", hostname: "dst-api.example.test"}
    }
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
        total: 1,
        tcp: 1,
        udp: 0,
        other: 0,
        total_bytes: 8_192,
        total_packets: 24,
        avg_bps: 0.0,
        avg_pps: 0.0,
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
