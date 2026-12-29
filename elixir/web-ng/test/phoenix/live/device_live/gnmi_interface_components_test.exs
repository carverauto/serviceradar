defmodule ServiceRadarWebNGWeb.DeviceLive.GnmiInterfaceComponentsTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNGWeb.Dashboard.Plugins.Timeseries.Metrics, as: TimeseriesMetrics
  alias ServiceRadarWebNGWeb.DeviceLive.InterfaceComponents
  alias ServiceRadarWebNGWeb.DeviceLive.InterfaceData
  alias ServiceRadarWebNGWeb.DeviceLive.InterfaceMetricsSection
  alias ServiceRadarWebNGWeb.DeviceLive.InterfaceTable
  alias ServiceRadarWebNGWeb.InterfaceLive.Show.Data, as: InterfaceShowData

  @moduletag :db_free

  defmodule GnmiMixedSRQL do
    @moduledoc false
    @behaviour ServiceRadarWebNG.SRQLBehaviour

    @impl true
    def query("in:interfaces" <> _, _opts) do
      {:ok,
       %{
         "results" => [
           %{
             "device_id" => "sr:synth-leaf-01",
             "interface_uid" => "ifindex:4",
             "if_index" => 4,
             "if_name" => "Ethernet1/1",
             "if_descr" => "Uplink Spine-01"
           }
         ]
       }}
    end

    def query("in:gnmi_metrics" <> _, _opts) do
      {:ok,
       %{
         "results" => [
           %{
             "interface" => "Ethernet1/1",
             "metric_name" => "gnmi.interface.in_octets",
             "timestamp" => "2026-01-01T00:05:00Z",
             "value" => 12_500
           },
           %{
             "interface" => "Ethernet1/2",
             "metric_name" => "gnmi.interface.mtu",
             "timestamp" => "2026-01-01T00:05:10Z",
             "value" => 9216
           }
         ]
       }}
    end

    def query(_query, _opts), do: {:ok, %{"results" => []}}

    @impl true
    def query_request(%{"query" => query}), do: query(query, %{})
  end

  test "merge_gnmi_interfaces preserves real if_index and appends gNMI-only interfaces" do
    inventory = [
      %{
        "interface_uid" => "ifindex:4",
        "if_index" => 4,
        "if_name" => "Ethernet1/1",
        "if_descr" => "Uplink Spine-01",
        "speed_bps" => 100_000_000_000
      }
    ]

    merged =
      InterfaceData.merge_gnmi_interfaces(inventory, GnmiMixedSRQL, "sr:synth-leaf-01", %{})

    assert length(merged) == 2

    eth1 = Enum.find(merged, &(&1["if_name"] == "Ethernet1/1"))
    assert eth1["if_index"] == 4
    assert eth1["gnmi_available"] == true
    assert "gnmi.interface.in_octets" in eth1["gnmi_metrics_available"]

    eth2 = Enum.find(merged, &(&1["if_name"] == "Ethernet1/2"))
    assert eth2["interface_uid"] == "gnmi:Ethernet1/2"
    assert is_nil(eth2["if_index"])
    assert eth2["gnmi_available"] == true
  end

  test "interface_table renders gNMI source badge and never fabricates a numeric ifIndex" do
    html =
      render_component(&InterfaceTable.table/1,
        interfaces: [
          %{
            "interface_uid" => "gnmi:Ethernet1/2",
            "if_index" => nil,
            "if_name" => "Ethernet1/2",
            "gnmi_available" => true,
            "gnmi_last_observed_at" => ~U[2026-01-01 00:05:10Z]
          }
        ],
        selected_interfaces: MapSet.new(),
        favorited_interfaces: MapSet.new(),
        device_uid: "sr:synth-leaf-01",
        timezone: "Etc/UTC",
        can_edit: true,
        interface_metrics_busy: false
      )

    doc = LazyHTML.from_fragment(html)
    assert doc |> LazyHTML.query("[data-testid='interface-source-gnmi']") |> Enum.any?()
    assert LazyHTML.text(doc) =~ "Ethernet1/2"
    assert LazyHTML.text(doc) =~ "gNMI"
  end

  test "gnmi_telemetry_card shows gNMI Candidate badge, respects probe permissions, and renders probe output" do
    gnmi_context = %{
      candidate: %{"detected" => true, "port" => 9339, "confidence" => "high", "protocol" => "gnmi"},
      assignment: %{
        id: "33333333-3333-4333-8333-333333333333",
        profile_id: "11111111-1111-4111-8111-111111111111",
        endpoint: "192.0.2.11:9339",
        pool_id: "pool-edge-01",
        sync_status: :synced,
        last_puback_at: ~U[2026-01-01 00:05:00Z],
        gap_count: 0,
        redacted_error: nil
      },
      assignments: []
    }

    probe_result = %{
      supported: true,
      has_proto: true,
      openconfig_interfaces_supported: true,
      gnmi_version: "0.10.0",
      latency_ms: 14,
      supported_encodings: ["PROTO", "JSON_IETF"],
      supported_models: [%{"name" => "openconfig-interfaces", "version" => "2.4.1"}]
    }

    permitted_html =
      render_component(&InterfaceComponents.gnmi_telemetry_card/1,
        device_uid: "sr:synth-leaf-01",
        gnmi_context: gnmi_context,
        can_probe_gnmi: true,
        gnmi_probe_loading: false,
        gnmi_probe_result: probe_result,
        gnmi_probe_error: nil,
        timezone: "Etc/UTC"
      )

    doc = LazyHTML.from_fragment(permitted_html)
    assert doc |> LazyHTML.query("#gnmi-candidate-badge") |> Enum.any?()
    assert doc |> LazyHTML.query("#test-gnmi-capabilities-button") |> Enum.any?()

    result_text = doc |> LazyHTML.query("#gnmi-capabilities-result") |> LazyHTML.text()
    assert result_text =~ "PROTO"
    assert result_text =~ "openconfig-interfaces"

    readonly_html =
      render_component(&InterfaceComponents.gnmi_telemetry_card/1,
        device_uid: "sr:synth-leaf-01",
        gnmi_context: %{gnmi_context | assignment: nil},
        can_probe_gnmi: false,
        gnmi_probe_loading: false,
        gnmi_probe_result: nil,
        gnmi_probe_error: nil,
        timezone: "Etc/UTC"
      )

    readonly_doc = LazyHTML.from_fragment(readonly_html)
    assert readonly_doc |> LazyHTML.query("#gnmi-onboard-candidate-button") |> Enum.any?()
    assert Enum.empty?(LazyHTML.query(readonly_doc, "#test-gnmi-capabilities-button"))

    non_gnmi_html =
      render_component(&InterfaceComponents.gnmi_telemetry_card/1,
        device_uid: "sr:synth-linux-host-01",
        gnmi_context: %{candidate: nil, assignment: nil, capabilities: nil, assignments: []},
        can_probe_gnmi: true,
        gnmi_probe_loading: false,
        gnmi_probe_result: nil,
        gnmi_probe_error: nil,
        timezone: "Etc/UTC"
      )

    non_gnmi_doc = LazyHTML.from_fragment(non_gnmi_html)
    assert Enum.empty?(LazyHTML.query(non_gnmi_doc, "#device-gnmi-panel"))
  end

  test "InterfaceLive.Show.Data.load_interface loads matching interface on multi-interface gNMI device" do
    {loaded, error} =
      InterfaceShowData.load_interface(GnmiMixedSRQL, "sr:synth-leaf-01", "ifindex:4", %{})

    assert is_nil(error)
    assert loaded["interface_uid"] == "ifindex:4"
    assert loaded["if_name"] == "Ethernet1/1"
    assert loaded["gnmi_available"] == true
    assert "gnmi.interface.in_octets" in loaded["gnmi_metrics_available"]
  end

  defmodule StarRocksJsonTagsGnmiSRQL do
    @moduledoc false
    @behaviour ServiceRadarWebNG.SRQLBehaviour

    @impl true
    def query("in:gnmi_metrics" <> _ = query, _opts) do
      cond do
        String.contains?(query, "agg:rate") and String.contains?(query, "in_errors") ->
          {:ok,
           %{
             "results" => [
               %{
                 "timestamp" => "2026-01-01T00:05:00Z",
                 "series" => "gnmi.interface.in_discards",
                 "value" => 0.2
               }
             ]
           }}

        String.contains?(query, "agg:rate") ->
          {:ok,
           %{
             "results" => [
               %{
                 "timestamp" => "2026-01-01T00:05:00Z",
                 "series" => "gnmi.interface.in_octets",
                 "value" => 500_000_000.0
               },
               %{
                 "timestamp" => "2026-01-01T00:05:00Z",
                 "series" => "gnmi.interface.out_octets",
                 "value" => 250_000_000.0
               }
             ]
           }}

        String.contains?(query, "agg:avg") ->
          {:ok,
           %{
             "results" => [
               %{
                 "timestamp" => "2026-01-01T00:05:00Z",
                 "series" => "gnmi.interface.mtu",
                 "value" => 9216.0
               }
             ]
           }}

        true ->
          {:ok,
           %{
             "results" => [
               %{
                 "metric_name" => "gnmi.interface.in_octets",
                 "timestamp" => "2026-01-01T00:05:00Z",
                 "tags" => ~s({"source":"gnmi","interface":"ethernet-1/1"}),
                 "value" => 10_000
               },
               %{
                 "metric_name" => "gnmi.interface.in_discards",
                 "timestamp" => "2026-01-01T00:05:00Z",
                 "tags" => ~s({"source":"gnmi","interface":"ethernet-1/1"}),
                 "value" => 4
               },
               %{
                 "metric_name" => "gnmi.interface.mtu",
                 "timestamp" => "2026-01-01T00:05:00Z",
                 "tags" => ~s({"source":"gnmi","interface":"ethernet-1/1"}),
                 "value" => 9216
               }
             ]
           }}
      end
    end

    def query(_query, _opts), do: {:ok, %{"results" => []}}

    @impl true
    def query_request(%{"query" => query}), do: query(query, %{})
  end

  test "StarRocks JSON-string tags merge into gNMI interfaces, auto-preview charts, and compute accurate utilization" do
    inventory = [
      %{
        "interface_uid" => "ifindex:32768",
        "if_index" => 32_768,
        "if_name" => "ethernet-1/1",
        "speed_bps" => 1_000_000_000
      }
    ]

    merged =
      InterfaceData.merge_gnmi_interfaces(inventory, StarRocksJsonTagsGnmiSRQL, "sr:synth-srl-01", %{})

    assert [iface] = merged
    assert iface["gnmi_available"] == true
    assert iface["telemetry_source"] == "gnmi"
    assert "gnmi.interface.mtu" in iface["gnmi_metrics_available"]

    # With 0 favorited interfaces, active gNMI interfaces auto-preview live charts and MTU/utilization gauges.
    metrics =
      InterfaceData.load_interface_metrics(
        StarRocksJsonTagsGnmiSRQL,
        "sr:synth-srl-01",
        MapSet.new(),
        MapSet.new(),
        merged,
        %{}
      )

    assert metrics.gnmi_auto_preview == true
    assert metrics.gnmi_interface_count == 1
    assert length(metrics.panels) == 1
    assert length(metrics.gnmi_extra_panels) == 1
    # 500_000_000 bps on a 1 Gbps link is 50.0% (must not double-multiply by 8).
    assert [%{interface: "ethernet-1/1", mtu: 9216, utilization_pct: 50.0}] = metrics.gnmi_gauges

    # Timeseries plugin formats gNMI octets as bits/sec and humanizes legends.
    assert TimeseriesMetrics.traffic_series?("gnmi.interface.in_octets")
    assert TimeseriesMetrics.unit_for_series("gnmi.interface.in_octets", %{}, :rate) == :bits_per_sec
    assert TimeseriesMetrics.unit_for_series("gnmi.interface.in_errors", %{}, :rate) == :errors_per_sec
    assert TimeseriesMetrics.unit_for_series("gnmi.interface.in_discards", %{}, :rate) == :count_per_sec
    assert TimeseriesMetrics.unit_for_series("gnmi.interface.mtu", %{}, :none) == :bytes
    assert TimeseriesMetrics.humanize_series_name("gnmi.interface.in_octets") == "Inbound Traffic"
    assert TimeseriesMetrics.humanize_series_name("gnmi.interface.fcs_errors") == "FCS Errors"

    # Enabling metrics for a gNMI interface succeeds instead of raising CaseClauseError.
    assert {:ok, %{metrics_enabled: true, metrics_selected: ["gnmi.interface.in_octets", "gnmi.interface.out_octets"]}} =
             InterfaceData.enabled_attrs({:ok, nil}, :gnmi)

    # gNMI telemetry card renders live streaming badge when active gNMI interfaces exist.
    card_html =
      render_component(&InterfaceComponents.gnmi_telemetry_card/1,
        device_uid: "sr:synth-srl-01",
        interfaces: merged,
        gnmi_context: %{candidate: nil, assignment: nil, capabilities: nil, assignments: []},
        can_probe_gnmi: false,
        timezone: "Etc/UTC"
      )

    assert card_html
           |> LazyHTML.from_fragment()
           |> LazyHTML.query("#gnmi-streaming-live-badge")
           |> LazyHTML.text() =~ "Streaming · 1 interface(s) · 3 metric(s)"

    # Metrics section renders auto-preview heading and MTU/utilization gauge without showing empty favorite state.
    section_html =
      render_component(&InterfaceMetricsSection.interface_metrics_section/1,
        metrics: %{metrics | panels: [], gnmi_extra_panels: []},
        device_uid: "sr:synth-srl-01",
        timezone: "Etc/UTC",
        can_edit: true
      )

    section_doc = LazyHTML.from_fragment(section_html)
    section_text = LazyHTML.text(section_doc)
    assert section_text =~ "Live gNMI Streaming Metrics"
    assert section_text =~ "MTU 9216 B"
    assert section_text =~ "Utilization 50.0%"
    assert section_doc |> LazyHTML.query("#gnmi-live-stream-indicator") |> LazyHTML.text() =~ "Live"
    assert section_doc |> LazyHTML.query("#interface-metrics-window-selector") |> Enum.any?()
    refute section_text =~ "No favorited interfaces yet"
  end
end
