defmodule ServiceRadar.Gnmi.Presets do
  @moduledoc """
  Canonical AI Fabric / GPU cluster and standard interface gNMI presets.

  Provides subscription paths and `metric_mappings` for:
  - `:standard_interface` - OpenConfig interface counters, MTU, errors, discards, and ON_CHANGE oper-status
  - `:spectrum_x_roce` - NVIDIA Spectrum-X / Cumulus / NVOS RoCEv2 QoS (PFC, ECN, CNP, drops, buffer watermarks), Optics DOM, and WJH hardware drops
  - `:arista_sonic_optics` - Arista EOS / SONiC interface counters, Optics transceiver DOM, and BGP ON_CHANGE session state
  - `:custom` - Empty template for operator-authored subscriptions and mappings
  """

  @preset_atoms [
    :standard_interface,
    :spectrum_x_roce,
    :arista_sonic_optics,
    :routing_control_plane,
    :custom
  ]

  @doc "Supported preset atom identifiers."
  @spec presets() :: [atom()]
  def presets, do: @preset_atoms

  @doc "Default subscriptions and metric mappings for `preset`."
  @spec for_preset(atom() | String.t(), keyword()) :: %{
          subscriptions: [map()],
          metric_mappings: [map()]
        }
  def for_preset(preset, opts \\ []) do
    sample_ns = Keyword.get(opts, :sample_interval_seconds, 10) * 1_000_000_000
    heartbeat_ns = Keyword.get(opts, :heartbeat_interval_seconds, 60) * 1_000_000_000

    case normalize_preset(preset) do
      :standard_interface ->
        %{
          subscriptions: standard_interface_subscriptions(sample_ns, heartbeat_ns),
          metric_mappings: standard_interface_mappings()
        }

      :spectrum_x_roce ->
        %{
          subscriptions:
            standard_interface_subscriptions(sample_ns, heartbeat_ns) ++
              roce_qos_subscriptions(sample_ns, heartbeat_ns) ++
              transceiver_subscriptions(
                max(sample_ns, 30_000_000_000),
                max(heartbeat_ns, 120_000_000_000)
              ) ++
              wjh_subscriptions(heartbeat_ns),
          metric_mappings:
            standard_interface_mappings() ++
              roce_qos_mappings() ++
              transceiver_mappings() ++
              wjh_mappings()
        }

      :arista_sonic_optics ->
        %{
          subscriptions:
            standard_interface_subscriptions(sample_ns, heartbeat_ns) ++
              transceiver_subscriptions(
                max(sample_ns, 30_000_000_000),
                max(heartbeat_ns, 120_000_000_000)
              ) ++
              bgp_subscriptions(heartbeat_ns),
          metric_mappings:
            standard_interface_mappings() ++
              transceiver_mappings() ++
              bgp_mappings()
        }

      :routing_control_plane ->
        %{
          subscriptions: routing_control_plane_subscriptions(sample_ns, heartbeat_ns),
          metric_mappings: routing_control_plane_mappings()
        }

      :custom ->
        %{subscriptions: [], metric_mappings: []}
    end
  end

  defp normalize_preset(preset) when preset in @preset_atoms, do: preset
  defp normalize_preset("standard_interface"), do: :standard_interface
  defp normalize_preset("spectrum_x_roce"), do: :spectrum_x_roce
  defp normalize_preset("arista_sonic_optics"), do: :arista_sonic_optics
  defp normalize_preset("routing_control_plane"), do: :routing_control_plane
  defp normalize_preset("custom"), do: :custom
  defp normalize_preset(_), do: :custom

  defp standard_interface_subscriptions(sample_ns, heartbeat_ns) do
    [
      %{
        "path" => "/interfaces/interface[name=*]/state/counters",
        "mode" => "SAMPLE",
        "sample_interval_ns" => sample_ns,
        "heartbeat_interval_ns" => heartbeat_ns
      },
      %{
        "path" => "/interfaces/interface[name=*]/state/oper-status",
        "mode" => "ON_CHANGE",
        "sample_interval_ns" => 0,
        "heartbeat_interval_ns" => heartbeat_ns
      }
    ]
  end

  defp roce_qos_subscriptions(sample_ns, heartbeat_ns) do
    [
      %{
        "path" => "/qos/interfaces/interface[interface-id=*]/state",
        "mode" => "SAMPLE",
        "sample_interval_ns" => sample_ns,
        "heartbeat_interval_ns" => heartbeat_ns
      }
    ]
  end

  defp transceiver_subscriptions(sample_ns, heartbeat_ns) do
    [
      %{
        "path" => "/components/component[name=*]/transceiver/state",
        "mode" => "SAMPLE",
        "sample_interval_ns" => sample_ns,
        "heartbeat_interval_ns" => heartbeat_ns
      }
    ]
  end

  defp wjh_subscriptions(heartbeat_ns) do
    [
      %{
        "path" => "/system/wjh/events/event",
        "mode" => "ON_CHANGE",
        "sample_interval_ns" => 0,
        "heartbeat_interval_ns" => heartbeat_ns
      }
    ]
  end

  defp bgp_subscriptions(heartbeat_ns) do
    [
      %{
        "path" =>
          "/network-instances/network-instance/protocols/protocol/bgp/neighbors/neighbor/state/session-state",
        "mode" => "ON_CHANGE",
        "sample_interval_ns" => 0,
        "heartbeat_interval_ns" => heartbeat_ns
      }
    ]
  end

  defp standard_interface_mappings do
    [
      counter_mapping(
        "/interfaces/interface/state/counters/in-octets",
        "gnmi.interface.in_octets",
        "By"
      ),
      counter_mapping(
        "/interfaces/interface/state/counters/out-octets",
        "gnmi.interface.out_octets",
        "By"
      ),
      counter_mapping(
        "/interfaces/interface/state/counters/in-errors",
        "gnmi.interface.in_errors",
        "1"
      ),
      counter_mapping(
        "/interfaces/interface/state/counters/out-errors",
        "gnmi.interface.out_errors",
        "1"
      ),
      counter_mapping(
        "/interfaces/interface/state/counters/in-discards",
        "gnmi.interface.in_discards",
        "1"
      ),
      counter_mapping(
        "/interfaces/interface/state/counters/out-discards",
        "gnmi.interface.out_discards",
        "1"
      ),
      counter_mapping(
        "/interfaces/interface/state/counters/in-fcs-errors",
        "gnmi.interface.fcs_errors",
        "1"
      ),
      gauge_mapping("/interfaces/interface/state/mtu", "gnmi.interface.mtu", "By"),
      event_mapping("/interfaces/interface/state/oper-status", "interface_oper_status")
    ]
  end

  defp roce_qos_mappings do
    [
      counter_mapping("/qos/interfaces/interface/state/ecn-marked", "gnmi.qos.ecn_marked", "1"),
      counter_mapping("/qos/interfaces/interface/state/pfc-rx-frames", "gnmi.qos.pfc_rx", "1"),
      counter_mapping("/qos/interfaces/interface/state/pfc-tx-frames", "gnmi.qos.pfc_tx", "1"),
      counter_mapping("/qos/interfaces/interface/state/cnp-rx-frames", "gnmi.qos.cnp_rx", "1"),
      counter_mapping("/qos/interfaces/interface/state/cnp-tx-frames", "gnmi.qos.cnp_tx", "1"),
      counter_mapping(
        "/qos/interfaces/interface/state/dropped-pkts",
        "gnmi.qos.queue_drops",
        "1"
      ),
      gauge_mapping(
        "/qos/interfaces/interface/state/buffer-watermark",
        "gnmi.qos.buffer_watermark",
        "By"
      )
    ]
  end

  defp transceiver_mappings do
    [
      gauge_mapping(
        "/components/component/transceiver/state/output-power",
        "gnmi.transceiver.tx_power",
        "dBm"
      ),
      gauge_mapping(
        "/components/component/transceiver/state/input-power",
        "gnmi.transceiver.rx_power",
        "dBm"
      ),
      gauge_mapping(
        "/components/component/transceiver/state/temperature",
        "gnmi.transceiver.temperature",
        "Cel"
      ),
      gauge_mapping(
        "/components/component/transceiver/state/voltage",
        "gnmi.transceiver.voltage",
        "V"
      ),
      gauge_mapping(
        "/components/component/transceiver/state/pre-fec-ber",
        "gnmi.transceiver.pre_fec_ber",
        "1"
      ),
      counter_mapping(
        "/components/component/transceiver/state/post-fec-uncorrectable",
        "gnmi.transceiver.post_fec_uncorrectable",
        "1"
      )
    ]
  end

  defp wjh_mappings do
    [event_mapping("/system/wjh/events/event", "wjh_hardware_drop")]
  end

  defp bgp_mappings do
    [
      event_mapping(
        "/network-instances/network-instance/protocols/protocol/bgp/neighbors/neighbor/state/session-state",
        "bgp_session_state"
      )
    ]
  end

  defp routing_control_plane_subscriptions(sample_ns, heartbeat_ns) do
    [
      %{
        "path" =>
          "/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/bgp/neighbors/neighbor[neighbor-address=*]/afi-safis/afi-safi[afi-safi-name=*]/state/prefixes/received",
        "mode" => "SAMPLE",
        "sample_interval_ns" => sample_ns,
        "heartbeat_interval_ns" => heartbeat_ns
      },
      %{
        "path" =>
          "/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/bgp/neighbors/neighbor[neighbor-address=*]/afi-safis/afi-safi[afi-safi-name=*]/state/prefixes/sent",
        "mode" => "SAMPLE",
        "sample_interval_ns" => sample_ns,
        "heartbeat_interval_ns" => heartbeat_ns
      },
      %{
        "path" =>
          "/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/bgp/neighbors/neighbor[neighbor-address=*]/state/messages/received/UPDATE",
        "mode" => "SAMPLE",
        "sample_interval_ns" => sample_ns,
        "heartbeat_interval_ns" => heartbeat_ns
      },
      %{
        "path" =>
          "/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/bgp/neighbors/neighbor[neighbor-address=*]/state/messages/sent/UPDATE",
        "mode" => "SAMPLE",
        "sample_interval_ns" => sample_ns,
        "heartbeat_interval_ns" => heartbeat_ns
      },
      %{
        "path" =>
          "/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/isis/interfaces/interface[interface-id=*]/levels/level[level-number=*]/adjacencies/adjacency[system-id=*]/state/count",
        "mode" => "SAMPLE",
        "sample_interval_ns" => sample_ns,
        "heartbeat_interval_ns" => heartbeat_ns
      },
      %{
        "path" =>
          "/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/ospfv2/areas/area[identifier=*]/interfaces/interface[id=*]/neighbors/neighbor[router-id=*]/state/count",
        "mode" => "SAMPLE",
        "sample_interval_ns" => sample_ns,
        "heartbeat_interval_ns" => heartbeat_ns
      },
      %{
        "path" =>
          "/bfd/interfaces/interface[id=*]/peers/peer[local-discriminator=*]/state/session-up",
        "mode" => "SAMPLE",
        "sample_interval_ns" => sample_ns,
        "heartbeat_interval_ns" => heartbeat_ns
      },
      %{
        "path" =>
          "/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/bgp/neighbors/neighbor[neighbor-address=*]/state/session-state",
        "mode" => "ON_CHANGE",
        "sample_interval_ns" => 0,
        "heartbeat_interval_ns" => heartbeat_ns
      },
      %{
        "path" =>
          "/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/isis/interfaces/interface[interface-id=*]/levels/level[level-number=*]/adjacencies/adjacency[system-id=*]/state/adjacency-state",
        "mode" => "ON_CHANGE",
        "sample_interval_ns" => 0,
        "heartbeat_interval_ns" => heartbeat_ns
      },
      %{
        "path" =>
          "/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/ospfv2/areas/area[identifier=*]/interfaces/interface[id=*]/neighbors/neighbor[router-id=*]/state/adjacency-state",
        "mode" => "ON_CHANGE",
        "sample_interval_ns" => 0,
        "heartbeat_interval_ns" => heartbeat_ns
      },
      %{
        "path" =>
          "/bfd/interfaces/interface[id=*]/peers/peer[local-discriminator=*]/state/session-state",
        "mode" => "ON_CHANGE",
        "sample_interval_ns" => 0,
        "heartbeat_interval_ns" => heartbeat_ns
      }
    ]
  end

  defp routing_control_plane_mappings do
    [
      gauge_mapping(
        "/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/bgp/neighbors/neighbor[neighbor-address=*]/afi-safis/afi-safi[afi-safi-name=*]/state/prefixes/received",
        "gnmi.routing.bgp.prefixes_received",
        "1"
      ),
      gauge_mapping(
        "/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/bgp/neighbors/neighbor[neighbor-address=*]/afi-safis/afi-safi[afi-safi-name=*]/state/prefixes/sent",
        "gnmi.routing.bgp.prefixes_sent",
        "1"
      ),
      counter_mapping(
        "/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/bgp/neighbors/neighbor[neighbor-address=*]/state/messages/received/UPDATE",
        "gnmi.routing.bgp.updates_received",
        "1"
      ),
      counter_mapping(
        "/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/bgp/neighbors/neighbor[neighbor-address=*]/state/messages/sent/UPDATE",
        "gnmi.routing.bgp.updates_sent",
        "1"
      ),
      gauge_mapping(
        "/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/isis/interfaces/interface[interface-id=*]/levels/level[level-number=*]/adjacencies/adjacency[system-id=*]/state/count",
        "gnmi.routing.isis.adjacency_count",
        "1"
      ),
      gauge_mapping(
        "/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/ospfv2/areas/area[identifier=*]/interfaces/interface[id=*]/neighbors/neighbor[router-id=*]/state/count",
        "gnmi.routing.ospf.neighbor_count",
        "1"
      ),
      gauge_mapping(
        "/bfd/interfaces/interface[id=*]/peers/peer[local-discriminator=*]/state/session-up",
        "gnmi.routing.bfd.session_up",
        "1"
      ),
      event_mapping(
        "/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/bgp/neighbors/neighbor[neighbor-address=*]/state/session-state",
        "bgp_session_state"
      ),
      event_mapping(
        "/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/isis/interfaces/interface[interface-id=*]/levels/level[level-number=*]/adjacencies/adjacency[system-id=*]/state/adjacency-state",
        "isis_adjacency_state"
      ),
      event_mapping(
        "/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/ospfv2/areas/area[identifier=*]/interfaces/interface[id=*]/neighbors/neighbor[router-id=*]/state/adjacency-state",
        "ospf_neighbor_state"
      ),
      event_mapping(
        "/bfd/interfaces/interface[id=*]/peers/peer[local-discriminator=*]/state/session-state",
        "bfd_session_state"
      )
    ]
  end

  defp counter_mapping(path, name, unit) do
    %{
      "gnmi_path_pattern" => path,
      "metric_name" => name,
      "kind" => "sum_cumulative",
      "unit" => unit,
      "signal" => "metric"
    }
  end

  defp gauge_mapping(path, name, unit) do
    %{
      "gnmi_path_pattern" => path,
      "metric_name" => name,
      "kind" => "gauge",
      "unit" => unit,
      "signal" => "metric"
    }
  end

  defp event_mapping(path, event_kind) do
    %{
      "gnmi_path_pattern" => path,
      "event_kind" => event_kind,
      "signal" => "ocsf_event"
    }
  end
end
