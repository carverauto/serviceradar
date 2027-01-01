defmodule ServiceRadarWebNGWeb.Settings.GnmiProfilesLive.Index.MetricsPresets do
  @moduledoc false

  alias ServiceRadar.Gnmi.Presets

  @metric_groups [
    %{
      key: "in_octets",
      label: "Inbound Octets",
      detail: "gnmi.interface.in_octets (Sum, By)",
      paths: ["/interfaces/interface/state/counters/in-octets"]
    },
    %{
      key: "out_octets",
      label: "Outbound Octets",
      detail: "gnmi.interface.out_octets (Sum, By)",
      paths: ["/interfaces/interface/state/counters/out-octets"]
    },
    %{
      key: "mtu",
      label: "Interface MTU",
      detail: "gnmi.interface.mtu (Gauge, By)",
      paths: ["/interfaces/interface/state/mtu"]
    },
    %{
      key: "errors_discards_fcs",
      label: "Errors, Discards & FCS",
      detail: "in/out errors, discards, in-fcs-errors",
      paths: [
        "/interfaces/interface/state/counters/in-errors",
        "/interfaces/interface/state/counters/out-errors",
        "/interfaces/interface/state/counters/in-discards",
        "/interfaces/interface/state/counters/out-discards",
        "/interfaces/interface/state/counters/in-fcs-errors"
      ]
    },
    %{
      key: "roce_qos",
      label: "RoCEv2 / Lossless QoS",
      detail: "ECN, PFC rx/tx, CNP rx/tx, queue drops, buffer watermark",
      paths: [
        "/qos/interfaces/interface/state/ecn-marked",
        "/qos/interfaces/interface/state/pfc-rx-frames",
        "/qos/interfaces/interface/state/pfc-tx-frames",
        "/qos/interfaces/interface/state/cnp-rx-frames",
        "/qos/interfaces/interface/state/cnp-tx-frames",
        "/qos/interfaces/interface/state/dropped-pkts",
        "/qos/interfaces/interface/state/buffer-watermark"
      ]
    },
    %{
      key: "optics_dom",
      label: "Optics / Transceiver DOM",
      detail: "Tx/Rx power (dBm), temp, voltage, pre/post-FEC BER",
      paths: [
        "/components/component/transceiver/state/output-power",
        "/components/component/transceiver/state/input-power",
        "/components/component/transceiver/state/temperature",
        "/components/component/transceiver/state/voltage",
        "/components/component/transceiver/state/pre-fec-ber",
        "/components/component/transceiver/state/post-fec-uncorrectable"
      ]
    },
    %{
      key: "wjh_events",
      label: "WJH Hardware Drop Events (OCSF)",
      detail: "ON_CHANGE /system/wjh/events/event -> OCSF 4001",
      paths: ["/system/wjh/events/event"]
    },
    %{
      key: "bgp_state",
      label: "BGP Session State (OCSF)",
      detail: "ON_CHANGE BGP neighbor session-state -> OCSF 4001",
      paths: [
        "/network-instances/network-instance/protocols/protocol/bgp/neighbors/neighbor/state/session-state"
      ]
    },
    %{
      key: "routing_bgp_counters",
      label: "Routing: BGP Prefixes & Updates",
      detail: "gnmi.routing.bgp.{prefixes_received,prefixes_sent,updates_received,updates_sent}",
      paths: [
        "/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/bgp/neighbors/neighbor[neighbor-address=*]/afi-safis/afi-safi[afi-safi-name=*]/state/prefixes/received",
        "/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/bgp/neighbors/neighbor[neighbor-address=*]/afi-safis/afi-safi[afi-safi-name=*]/state/prefixes/sent",
        "/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/bgp/neighbors/neighbor[neighbor-address=*]/state/messages/received/UPDATE",
        "/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/bgp/neighbors/neighbor[neighbor-address=*]/state/messages/sent/UPDATE"
      ]
    },
    %{
      key: "routing_bgp_state",
      label: "Routing: BGP Session State (OCSF)",
      detail: "ON_CHANGE keyed BGP neighbor session-state -> OCSF 4001",
      paths: [
        "/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/bgp/neighbors/neighbor[neighbor-address=*]/state/session-state"
      ]
    },
    %{
      key: "routing_igp_state",
      label: "Routing: IS-IS & OSPFv2 Adjacencies (OCSF)",
      detail: "ON_CHANGE IS-IS and OSPFv2 adjacency-state -> OCSF 4001",
      paths: [
        "/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/isis/interfaces/interface[interface-id=*]/levels/level[level-number=*]/adjacencies/adjacency[system-id=*]/state/adjacency-state",
        "/network-instances/network-instance[name=*]/protocols/protocol[identifier=*][name=*]/ospfv2/areas/area[identifier=*]/interfaces/interface[id=*]/neighbors/neighbor[router-id=*]/state/adjacency-state"
      ]
    },
    %{
      key: "routing_bfd_state",
      label: "Routing: BFD Session State (OCSF)",
      detail: "ON_CHANGE /bfd/interfaces/.../session-state -> OCSF 4001",
      paths: [
        "/bfd/interfaces/interface[id=*]/peers/peer[local-discriminator=*]/state/session-state"
      ]
    }
  ]

  @preset_options [
    %{
      id: "standard_interface",
      label: "Standard Interface",
      description: "OpenConfig interface octets, MTU, errors/discards/FCS, and ON_CHANGE link oper-status."
    },
    %{
      id: "spectrum_x_roce",
      label: "AI Fabric: Spectrum-X RoCEv2",
      description:
        "Interface telemetry plus lossless RoCEv2 QoS (ECN/PFC/CNP/drops), Optics DOM, and NVIDIA WJH OCSF drop events."
    },
    %{
      id: "arista_sonic_optics",
      label: "AI Fabric: Arista / SONiC Optics",
      description: "Interface telemetry plus Optics transceiver DOM and ON_CHANGE BGP neighbor state transitions."
    },
    %{
      id: "routing_control_plane",
      label: "Routing Control Plane",
      description:
        "OpenConfig network-instance BGP prefix/update counters, BGP/IS-IS/OSPF adjacency state, and BFD session-state transitions."
    },
    %{
      id: "custom",
      label: "Custom",
      description: "Compose custom gNMI subscription paths and metric_mappings."
    }
  ]

  def metric_groups, do: @metric_groups
  def preset_options, do: @preset_options

  def preset_label("standard_interface"), do: "Standard Interface"
  def preset_label("spectrum_x_roce"), do: "Spectrum-X RoCEv2"
  def preset_label("arista_sonic_optics"), do: "Arista / SONiC Optics"
  def preset_label("routing_control_plane"), do: "Routing Control Plane"
  def preset_label("custom"), do: "Custom"
  def preset_label(nil), do: "Custom"
  def preset_label(""), do: "Custom"
  def preset_label(other) when is_atom(other), do: other |> Atom.to_string() |> preset_label()
  def preset_label(other), do: to_string(other)

  @doc "Derives selected metric checkbox keys from existing `metric_mappings` or `preset`."
  def selected_keys_from_profile(preset, mappings) when is_list(mappings) and mappings != [] do
    patterns = MapSet.new(mappings, &(&1["gnmi_path_pattern"] || &1[:gnmi_path_pattern]))

    selected =
      for group <- @metric_groups,
          Enum.any?(group.paths, &MapSet.member?(patterns, &1)),
          do: group.key

    if selected == [] and to_string(preset) != "custom" do
      selected_keys_for_preset(preset)
    else
      selected
    end
  end

  def selected_keys_from_profile(preset, _mappings), do: selected_keys_for_preset(preset)

  def selected_keys_for_preset(preset) do
    case to_string(preset) do
      "standard_interface" ->
        ~w(in_octets out_octets mtu errors_discards_fcs)

      "spectrum_x_roce" ->
        ~w(in_octets out_octets mtu errors_discards_fcs roce_qos optics_dom wjh_events)

      "arista_sonic_optics" ->
        ~w(in_octets out_octets mtu errors_discards_fcs optics_dom bgp_state)

      "routing_control_plane" ->
        ~w(routing_bgp_counters routing_bgp_state routing_igp_state routing_bfd_state)

      _ ->
        ~w(in_octets out_octets mtu)
    end
  end

  @doc """
  Builds `{subscriptions, metric_mappings}` from checked `selected_keys` and
  intervals, keeping `oper-status` `ON_CHANGE` whenever any interface counter is
  checked.
  """
  def compile_selection(selected_keys, opts \\ []) when is_list(selected_keys) do
    selected = MapSet.new(selected_keys, &to_string/1)
    sample_sec = max(Keyword.get(opts, :sample_interval_seconds, 10), 1)
    heartbeat_sec = max(Keyword.get(opts, :heartbeat_interval_seconds, 60), 1)
    sample_ns = sample_sec * 1_000_000_000
    heartbeat_ns = heartbeat_sec * 1_000_000_000

    roce =
      Presets.for_preset(:spectrum_x_roce,
        sample_interval_seconds: sample_sec,
        heartbeat_interval_seconds: heartbeat_sec
      )

    arista =
      Presets.for_preset(:arista_sonic_optics,
        sample_interval_seconds: sample_sec,
        heartbeat_interval_seconds: heartbeat_sec
      )

    routing =
      Presets.for_preset(:routing_control_plane,
        sample_interval_seconds: sample_sec,
        heartbeat_interval_seconds: heartbeat_sec
      )

    all_mappings =
      Enum.uniq_by(
        roce.metric_mappings ++ arista.metric_mappings ++ routing.metric_mappings,
        & &1["gnmi_path_pattern"]
      )

    interface_selected? =
      Enum.any?(~w(in_octets out_octets mtu errors_discards_fcs), &MapSet.member?(selected, &1))

    selected_paths =
      @metric_groups
      |> Enum.filter(&MapSet.member?(selected, &1.key))
      |> Enum.flat_map(& &1.paths)
      |> MapSet.new()

    routing_subscriptions =
      Enum.filter(routing.subscriptions, fn sub ->
        MapSet.member?(selected_paths, sub["path"])
      end)

    subscriptions =
      []
      |> maybe_append(interface_selected?, [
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
      ])
      |> maybe_append(MapSet.member?(selected, "mtu"), [
        %{
          "path" => "/interfaces/interface[name=*]/state/mtu",
          "mode" => "SAMPLE",
          "sample_interval_ns" => sample_ns,
          "heartbeat_interval_ns" => heartbeat_ns
        }
      ])
      |> maybe_append(MapSet.member?(selected, "roce_qos"), [
        %{
          "path" => "/qos/interfaces/interface[interface-id=*]/state",
          "mode" => "SAMPLE",
          "sample_interval_ns" => sample_ns,
          "heartbeat_interval_ns" => heartbeat_ns
        }
      ])
      |> maybe_append(MapSet.member?(selected, "optics_dom"), [
        %{
          "path" => "/components/component[name=*]/transceiver/state",
          "mode" => "SAMPLE",
          "sample_interval_ns" => max(sample_ns, 30_000_000_000),
          "heartbeat_interval_ns" => max(heartbeat_ns, 120_000_000_000)
        }
      ])
      |> maybe_append(MapSet.member?(selected, "wjh_events"), [
        %{
          "path" => "/system/wjh/events/event",
          "mode" => "ON_CHANGE",
          "sample_interval_ns" => 0,
          "heartbeat_interval_ns" => heartbeat_ns
        }
      ])
      |> maybe_append(MapSet.member?(selected, "bgp_state"), [
        %{
          "path" => "/network-instances/network-instance/protocols/protocol/bgp/neighbors/neighbor/state/session-state",
          "mode" => "ON_CHANGE",
          "sample_interval_ns" => 0,
          "heartbeat_interval_ns" => heartbeat_ns
        }
      ])
      |> maybe_append(routing_subscriptions != [], routing_subscriptions)

    selected_paths =
      if interface_selected? do
        MapSet.put(selected_paths, "/interfaces/interface/state/oper-status")
      else
        selected_paths
      end

    metric_mappings =
      Enum.filter(all_mappings, fn mapping ->
        MapSet.member?(selected_paths, mapping["gnmi_path_pattern"])
      end)

    %{subscriptions: subscriptions, metric_mappings: metric_mappings}
  end

  defp maybe_append(list, true, items), do: list ++ items
  defp maybe_append(list, false, _items), do: list
end
