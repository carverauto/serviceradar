defmodule ServiceRadar.Gnmi.CapabilitySuggestions do
  @moduledoc """
  Derives curated additive gNMI subscription and `metric_mappings` quick-picks
  from a device's cached `capabilities_cache["supported_models"]` payload.

  Suggestions are advisory; operators can inspect and edit paths before adding
  them to `GnmiDeviceOverride.extra_subscriptions` / `extra_metric_mappings`.
  """

  @type suggestion :: %{
          id: String.t(),
          label: String.t(),
          description: String.t(),
          matched_models: [String.t()],
          subscriptions: [map()],
          metric_mappings: [map()]
        }

  @doc """
  Maps a `capabilities_cache` map (as stored on `GnmiTargetAssignment`) to
  matching OpenConfig quick-pick suggestions.
  """
  @spec from_capabilities(map() | nil) :: [suggestion()]
  def from_capabilities(capabilities) when is_map(capabilities) do
    models = extract_model_names(capabilities)

    if models == [] do
      []
    else
      []
      |> maybe_add(models, &optics_model?/1, &optics_suggestion/1)
      |> maybe_add(models, &bgp_model?/1, &bgp_suggestion/1)
      |> maybe_add(models, &qos_model?/1, &qos_suggestion/1)
      |> maybe_add(models, &system_model?/1, &system_suggestion/1)
      |> Enum.reverse()
    end
  end

  def from_capabilities(_), do: []

  defp maybe_add(acc, models, matcher, builder) do
    case Enum.filter(models, matcher) do
      [] -> acc
      matched -> [builder.(matched) | acc]
    end
  end

  defp extract_model_names(capabilities) do
    raw =
      Map.get(capabilities, "supported_models") ||
        Map.get(capabilities, :supported_models) ||
        []

    raw
    |> List.wrap()
    |> Enum.map(fn
      name when is_binary(name) -> String.trim(name)
      %{} = entry -> String.trim(to_string(Map.get(entry, "name") || Map.get(entry, :name) || ""))
      _ -> ""
    end)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp optics_model?(name) do
    lower = normalize_model_name(name)

    lower == "openconfig-platform-transceiver" or
      lower == "openconfig-platform" or
      String.contains?(lower, "platform-transceiver")
  end

  defp bgp_model?(name) do
    lower = normalize_model_name(name)
    lower == "openconfig-bgp" or lower == "openconfig-network-instance"
  end

  defp qos_model?(name) do
    lower = normalize_model_name(name)
    lower == "openconfig-qos" or String.contains?(lower, "openconfig-qos")
  end

  defp system_model?(name) do
    lower = normalize_model_name(name)
    lower == "openconfig-system" or String.contains?(lower, "openconfig-system")
  end

  defp normalize_model_name(name) do
    name
    |> String.split(":")
    |> List.last()
    |> String.downcase()
  end

  defp optics_suggestion(matched_models) do
    %{
      id: "optics_dom",
      label: "Optics / Transceiver DOM",
      description: "Optical transmit/receive power, temperature, voltage, and FEC counters",
      matched_models: matched_models,
      subscriptions: [
        %{
          "path" => "/components/component[name=*]/transceiver/state",
          "mode" => "SAMPLE",
          "sample_interval_ns" => 30_000_000_000,
          "heartbeat_interval_ns" => 120_000_000_000
        }
      ],
      metric_mappings: [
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
    }
  end

  defp bgp_suggestion(matched_models) do
    %{
      id: "bgp",
      label: "BGP Neighbor Session State",
      description: "ON_CHANGE BGP neighbor session state transitions",
      matched_models: matched_models,
      subscriptions: [
        %{
          "path" =>
            "/network-instances/network-instance/protocols/protocol/bgp/neighbors/neighbor/state/session-state",
          "mode" => "ON_CHANGE",
          "sample_interval_ns" => 0,
          "heartbeat_interval_ns" => 60_000_000_000
        }
      ],
      metric_mappings: [
        %{
          "gnmi_path_pattern" =>
            "/network-instances/network-instance/protocols/protocol/bgp/neighbors/neighbor/state/session-state",
          "event_kind" => "bgp_session_state",
          "signal" => "ocsf_event"
        }
      ]
    }
  end

  defp qos_suggestion(matched_models) do
    %{
      id: "qos",
      label: "RoCEv2 / Lossless QoS",
      description: "ECN marking, PFC pause frames, CNP counters, drops, and buffer watermarks",
      matched_models: matched_models,
      subscriptions: [
        %{
          "path" => "/qos/interfaces/interface[interface-id=*]/state",
          "mode" => "SAMPLE",
          "sample_interval_ns" => 10_000_000_000,
          "heartbeat_interval_ns" => 60_000_000_000
        }
      ],
      metric_mappings: [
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
    }
  end

  defp system_suggestion(matched_models) do
    %{
      id: "system",
      label: "System CPU & Memory",
      description: "OpenConfig CPU utilization and system memory state subscriptions",
      matched_models: matched_models,
      subscriptions: [
        %{
          "path" => "/system/cpus/cpu[index=*]/state",
          "mode" => "SAMPLE",
          "sample_interval_ns" => 30_000_000_000,
          "heartbeat_interval_ns" => 120_000_000_000
        },
        %{
          "path" => "/system/memory/state",
          "mode" => "SAMPLE",
          "sample_interval_ns" => 30_000_000_000,
          "heartbeat_interval_ns" => 120_000_000_000
        }
      ],
      metric_mappings: []
    }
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
end
