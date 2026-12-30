defmodule ServiceRadar.EventWriter.Processors.AnalyticsSignals.AnomalyDevice do
  @moduledoc false

  alias ServiceRadar.EventWriter.DeviceCorrelation
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.Fields

  @structured_series_key_pattern ~r/^v\d+[:|]/

  def anomaly_detection_display_label(payload, series_key) do
    Fields.first_non_blank([
      get_in(payload, ["anomaly", "resource_label"]),
      get_in(payload, ["anomaly", "label"]),
      anomaly_detection_interface_label(payload),
      readable_series_key(series_key)
    ])
  end

  defp anomaly_detection_interface_label(payload) do
    target_device_ip = anomaly_detection_target_device_ip(payload)
    if_index = anomaly_detection_if_index(payload)
    interface_name = anomaly_detection_interface_name(payload)

    [target_device_ip, interface_name, if_index_label(if_index)]
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> nil
      parts -> Enum.join(parts, " ")
    end
  end

  defp if_index_label(nil), do: nil
  defp if_index_label(value), do: "ifIndex #{value}"

  def anomaly_detection_metric_name(payload, fallback) do
    source_identity = get_in(payload, ["source_identity"]) || %{}

    Fields.first_non_blank([
      get_in(payload, ["anomaly", "metric_name"]),
      get_in(payload, ["anomaly", "metadata", "metric_name"]),
      source_identity["metric_name"],
      payload["metric_name"],
      fallback
    ])
  end

  def anomaly_detection_if_index(payload) do
    source_identity = get_in(payload, ["source_identity"]) || %{}
    source_tags = source_identity["tags"] || %{}
    anomaly_tags = get_in(payload, ["anomaly", "tags"]) || %{}

    [
      get_in(payload, ["anomaly", "if_index"]),
      get_in(payload, ["anomaly", "metadata", "if_index"]),
      source_identity["if_index"],
      source_tags["if_index"],
      anomaly_tags["if_index"],
      payload["if_index"]
    ]
    |> Fields.first_present()
    |> Fields.normalize_int()
    |> positive_int()
  end

  defp positive_int(value) when is_integer(value) and value > 0, do: value
  defp positive_int(_value), do: nil

  defp readable_series_key(value) when is_binary(value) and value != "" do
    if structured_series_key?(value), do: nil, else: value
  end

  defp readable_series_key(_value), do: nil

  defp structured_series_key?(value), do: String.match?(value, @structured_series_key_pattern)

  def put_canonical_device_id(map, device_uid) when is_binary(device_uid) and device_uid != "" do
    Map.put(map, "device_id", device_uid)
  end

  def put_canonical_device_id(map, _device_uid), do: map

  def anomaly_detection_device(nil), do: %{}
  def anomaly_detection_device(device_uid), do: %{"uid" => device_uid}

  # Canonical re-key on ingest. Anomaly verdicts (edge spike + central seasonal)
  # and capacity-forecast verdicts arrive keyed by a raw host/agent/series id (for
  # example "ns03", "agent-ns03", "k8s-cp3-worker3"). Findings written under those
  # raw ids never join the canonical `sr:` device, so device-detail queries the
  # canonical uid and shows "No anomaly findings". We resolve the raw identity to
  # the canonical inventory device uid here so device.uid,
  # metadata.service_radar.device_uid, finding_info dimensions, and the deterministic
  # finding_uid are all coherently keyed off the canonical uid.
  #
  # `DeviceCorrelation.resolve/1` is cache-backed (one DB lookup per device per
  # burst) and fail-open (returns nil on miss or error), so on a miss we fall back
  # to the raw id label exactly as before — re-key is additive, never lossy.
  def anomaly_detection_interface_name(payload) do
    source_identity = get_in(payload, ["source_identity"]) || %{}
    source_tags = source_identity["tags"] || %{}
    anomaly_tags = get_in(payload, ["anomaly", "tags"]) || %{}

    Fields.first_non_blank([
      get_in(payload, ["anomaly", "interface_name"]),
      source_identity["interface_name"],
      source_tags["interface"],
      anomaly_tags["interface"],
      payload["interface_name"]
    ])
  end

  @doc """
  Resolves `{interface_uid, if_index}` for a gNMI finding whose wire `if_index`
  is absent (`0` or `nil`) and whose `interface_name` is present.

  Used strictly for episode grouping; never mutates `source_identity.if_index`.
  """
  @spec resolve_gnmi_interface(String.t() | nil, map()) ::
          %{interface_uid: String.t(), if_index: pos_integer() | nil} | nil
  def resolve_gnmi_interface(device_uid, payload)
      when is_binary(device_uid) and device_uid != "" and is_map(payload) do
    metric_class = anomaly_detection_metric_class(payload)
    if_name = anomaly_detection_interface_name(payload)

    cond do
      not gnmi_metric_class?(metric_class) -> nil
      not is_nil(anomaly_detection_if_index(payload)) -> nil
      is_nil(if_name) -> nil
      true -> DeviceCorrelation.resolve_interface_by_name(device_uid, if_name)
    end
  end

  def resolve_gnmi_interface(_device_uid, _payload), do: nil

  def anomaly_detection_device_uid(payload) do
    raw = anomaly_detection_raw_device_uid(payload)
    target_device_ip = anomaly_detection_target_device_ip(payload)
    metric_class = anomaly_detection_metric_class(payload)

    cond do
      gnmi_metric_class?(metric_class) ->
        resolve_gnmi_anomaly_device_uid(payload, raw)

      snmp_metric_class?(metric_class) ->
        resolve_snmp_anomaly_device_uid(payload, target_device_ip)

      true ->
        case DeviceCorrelation.resolve(
               anomaly_detection_correlation_candidate(payload, raw, target_device_ip)
             ) do
          uid when is_binary(uid) and uid != "" -> uid
          _ -> raw
        end
    end
  end

  defp resolve_gnmi_anomaly_device_uid(payload, raw) do
    source_identity = get_in(payload, ["source_identity"]) || %{}

    device_id =
      Fields.first_non_blank([
        source_identity["device_id"],
        payload["device_id"],
        payload["deviceId"],
        raw
      ])

    case device_id &&
           DeviceCorrelation.resolve(%{
             device_uid: device_id,
             partition: anomaly_detection_partition(payload)
           }) do
      uid when is_binary(uid) and uid != "" -> uid
      _ -> device_id
    end
  end

  defp resolve_snmp_anomaly_device_uid(payload, nil) do
    resolve_snmp_anomaly_device_uid(payload, nil, anomaly_detection_raw_device_uid(payload))
  end

  defp resolve_snmp_anomaly_device_uid(payload, target_device_ip) do
    resolve_snmp_anomaly_device_uid(
      payload,
      target_device_ip,
      anomaly_detection_raw_device_uid(payload)
    )
  end

  defp resolve_snmp_anomaly_device_uid(payload, target_device_ip, raw_device_uid) do
    metric_class = get_in(payload, ["anomaly", "metric_class"])

    case DeviceCorrelation.resolve_snmp_interface_metric(%{
           device_uid: raw_device_uid,
           target_device_ip: target_device_ip,
           partition: anomaly_detection_partition(payload),
           metric_name: anomaly_detection_metric_name(payload, metric_class),
           if_index: anomaly_detection_if_index(payload)
         }) do
      uid when is_binary(uid) and uid != "" -> uid
      _ -> {:withhold, snmp_anomaly_withhold_reason(target_device_ip)}
    end
  end

  defp snmp_anomaly_withhold_reason(nil), do: :snmp_target_missing
  defp snmp_anomaly_withhold_reason(_target_device_ip), do: :snmp_interface_metric_unresolvable

  def anomaly_detection_withheld_telemetry(payload, reason) do
    :telemetry.execute(
      [:serviceradar, :event_writer, :anomaly_detection, :withheld],
      %{count: 1},
      %{
        reason: reason,
        metric_class: get_in(payload, ["anomaly", "metric_class"]),
        metric_name:
          anomaly_detection_metric_name(payload, get_in(payload, ["anomaly", "metric_class"])),
        if_index: anomaly_detection_if_index(payload),
        target_device_ip: anomaly_detection_target_device_ip(payload)
      }
    )
  end

  defp anomaly_detection_raw_device_uid(payload) do
    Fields.first_non_blank([
      payload["device_uid"],
      payload["deviceUid"],
      payload["device_id"],
      payload["deviceId"],
      get_in(payload, ["device", "uid"]),
      get_in(payload, ["anomaly", "metadata", "device_uid"]),
      get_in(payload, ["anomaly", "metadata", "device_id"]),
      get_in(payload, ["anomaly", "metadata", "host_id"]),
      get_in(payload, ["anomaly", "series_key"])
    ])
  end

  defp anomaly_detection_correlation_candidate(payload, raw, target_device_ip) do
    anomaly_metadata = get_in(payload, ["anomaly", "metadata"]) || %{}

    # `target_device_ip` is the SNMP target identity (see
    # Observability.AnomalyDetection.SeriesKey: it is the polled device, not the
    # polling agent's own host). For an SNMP poll of a *remote* target the raw
    # device_uid/agent_id name the polling agent, so resolving by agent first
    # (DeviceCorrelation.resolve order: agent before ip) would re-key the finding
    # to the polling agent instead of the polled target. We surface the target ip
    # as the leading `:ip` candidate and, for SNMP findings that actually carry a
    # target ip, omit `agent_id` so the polled target wins. Self-poll SNMP (no
    # target ip) keeps `agent_id`, which is the only path that resolves the
    # agent-keyed device.
    metric_class = get_in(payload, ["anomaly", "metric_class"])
    snmp_target_poll? = snmp_metric_class?(metric_class) and not is_nil(target_device_ip)

    agent_id =
      if snmp_target_poll? do
        nil
      else
        Fields.first_non_blank([
          payload["agent_id"],
          payload["agentId"],
          anomaly_metadata["agent_id"],
          anomaly_metadata["agentId"]
        ])
      end

    %{
      device_uid: raw,
      agent_id: agent_id,
      hostname:
        Fields.first_non_blank([
          anomaly_metadata["host_id"],
          anomaly_metadata["hostname"],
          get_in(payload, ["device", "hostname"]),
          payload["hostname"],
          payload["host"]
        ]),
      ip:
        Fields.first_non_blank([
          target_device_ip,
          payload["device_ip"],
          payload["source_ip"],
          anomaly_metadata["device_ip"],
          anomaly_metadata["ip"]
        ]),
      partition:
        Fields.first_non_blank([
          payload["partition"],
          anomaly_metadata["partition"]
        ])
    }
  end

  def anomaly_detection_target_device_ip(payload) do
    source_identity = get_in(payload, ["source_identity"]) || %{}

    Fields.first_non_blank([
      payload["target_device_ip"],
      get_in(payload, ["anomaly", "target_device_ip"]),
      get_in(payload, ["anomaly", "metadata", "target_device_ip"]),
      source_identity["target_device_ip"]
    ])
  end

  defp anomaly_detection_partition(payload) do
    source_identity = get_in(payload, ["source_identity"]) || %{}
    anomaly_metadata = get_in(payload, ["anomaly", "metadata"]) || %{}

    Fields.first_non_blank([
      payload["partition"],
      payload["partition_id"],
      anomaly_metadata["partition"],
      anomaly_metadata["partition_id"],
      source_identity["partition"],
      source_identity["partition_id"]
    ])
  end

  defp anomaly_detection_metric_class(payload) do
    Fields.first_non_blank([
      get_in(payload, ["anomaly", "metric_class"]),
      get_in(payload, ["source_identity", "metric_class"])
    ])
  end

  defp gnmi_metric_class?(metric_class) when is_binary(metric_class) do
    metric_class == "gnmi" or String.starts_with?(metric_class, "gnmi.")
  end

  defp gnmi_metric_class?(_metric_class), do: false

  defp snmp_metric_class?(metric_class) when is_binary(metric_class) do
    metric_class == "snmp" or String.starts_with?(metric_class, "snmp.")
  end

  defp snmp_metric_class?(_metric_class), do: false
end
