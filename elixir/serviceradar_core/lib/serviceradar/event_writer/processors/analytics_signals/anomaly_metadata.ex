defmodule ServiceRadar.EventWriter.Processors.AnalyticsSignals.AnomalyMetadata do
  @moduledoc false

  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.AnomalyDevice
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.Fields
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.Routing
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.Schema
  alias ServiceRadar.EventWriter.Processors.AnomalyEpisodeRegistry
  alias ServiceRadar.Observability.AnomalyDetection.SeriesKey

  @ocsf_detection_finding_class_uid Schema.ocsf_detection_finding_class_uid()

  def anomaly_detection_message(payload) do
    payload["message"] || payload["description"] ||
      [
        "anomaly detection finding",
        get_in(payload, ["anomaly", "series_key"]),
        get_in(payload, ["anomaly", "state"])
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(": ")
  end

  def anomaly_detection_metadata(normalized, payload, device_uid) do
    finding_info = anomaly_detection_finding_info(payload, device_uid)
    capacity_forecast? = capacity_forecast_signal?(normalized, payload)
    source_type = if capacity_forecast?, do: "capacity_forecasting", else: "anomaly_detection"
    addon_id = if capacity_forecast?, do: "capacity-forecasting", else: "anomaly-detection"
    finding_type = if capacity_forecast?, do: "capacity_forecast", else: "anomaly"

    finding_source =
      if capacity_forecast?,
        do: "capacity_forecasting",
        else: Map.get(payload, "verdict_source", "central")

    series_key = detection_series_key(payload, capacity_forecast?, device_uid)
    metric_class = detection_metric_class(payload, capacity_forecast?)
    metric_name = AnomalyDevice.anomaly_detection_metric_name(payload, metric_class)
    resolved_interface = resolve_interface_enrichment(device_uid, payload, capacity_forecast?)
    if_index = AnomalyDevice.anomaly_detection_if_index(payload) || resolved_interface.if_index
    interface_uid = resolved_interface.interface_uid
    interface_name = resolved_interface.interface_name

    normalized
    |> Map.put("signal_type", "prediction")
    |> Map.put("event_type", finding_type)
    |> Map.put("primary_domain", "health")
    |> Map.put("finding_info", finding_info)
    |> Map.put(
      "security_signal",
      %{
        "kind" => "health",
        "source" => source_type,
        "finding_uid" => finding_info["uid"],
        "device_id" => device_uid,
        "series_key" => series_key,
        "metric_class" => metric_class,
        "metric_name" => metric_name,
        "if_index" => if_index,
        "interface_uid" => interface_uid
      }
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)
      |> Map.new()
    )
    |> Map.put(
      "service_radar",
      %{
        "source_type" => source_type,
        "addon_id" => addon_id,
        "finding_uid" => finding_info["uid"],
        "device_uid" => device_uid,
        "device_id" => device_uid,
        "series_key" => series_key,
        "metric_class" => metric_class,
        "metric_name" => metric_name,
        "if_index" => if_index,
        # verdict_source distinguishes an edge spike verdict ("edge-spike") from a
        # central one (default "central", later "central-seasonal"). SRQL/alerts
        # can filter/group on metadata.service_radar.verdict_source.
        "verdict_source" => finding_source,
        "ocsf_class" => "detection_finding"
      }
      |> maybe_put_non_nil("interface_uid", interface_uid)
      |> maybe_put_non_nil("interface_name", interface_name)
    )
    |> Map.put(
      "detection_finding",
      %{
        "type" => finding_type,
        "source" => finding_source,
        "device_id" => device_uid,
        "series_key" => series_key,
        "metric_class" => metric_class,
        "metric_name" => metric_name,
        "if_index" => if_index,
        "interface_uid" => interface_uid,
        "interface_name" => interface_name,
        "state" => get_in(payload, ["anomaly", "state"]),
        "score" => get_in(payload, ["anomaly", "score"]),
        "reason" => get_in(payload, ["anomaly", "reason"]),
        "consecutive_anomalous" => get_in(payload, ["anomaly", "consecutive_anomalous"]),
        "signals" => get_in(payload, ["anomaly", "signals"])
      }
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)
      |> Map.new()
    )
  end

  def capacity_forecast_signal?(normalized, payload) do
    event_type =
      normalized["event_type"] || payload["event_type"] || payload["eventType"] ||
        get_in(payload, ["capacity_forecast", "event_type"])

    provider = payload["provider"] || payload["source"] || payload["log_provider"]

    Fields.normalize_event_type(event_type) == "capacity_forecast" or
      Fields.normalize_event_type(provider) == "capacity_forecasting"
  end

  defp detection_series_key(payload, true) do
    get_in(payload, ["capacity_forecast", "resource_key"]) ||
      payload["resource_key"] ||
      get_in(payload, ["anomaly", "series_key"])
  end

  defp detection_series_key(payload, false, device_uid),
    do: anomaly_detection_series_key(payload, device_uid)

  defp detection_series_key(payload, capacity_forecast?, _device_uid),
    do: detection_series_key(payload, capacity_forecast?)

  defp detection_metric_class(payload, true) do
    get_in(payload, ["capacity_forecast", "metric_name"]) ||
      payload["metric_name"] ||
      get_in(payload, ["anomaly", "metric_class"])
  end

  defp detection_metric_class(payload, false), do: get_in(payload, ["anomaly", "metric_class"])

  defp anomaly_detection_finding_info(payload, device_uid) do
    existing = if is_map(payload["finding_info"]), do: payload["finding_info"], else: %{}
    series_key = anomaly_detection_series_key(payload, device_uid)
    metric_class = get_in(payload, ["anomaly", "metric_class"])

    detector =
      AnomalyEpisodeRegistry.episode_detector(payload, payload["anomaly"] || %{}, %{}, %{})

    uid = anomaly_detection_finding_uid(device_uid, series_key, metric_class, detector)

    existing
    |> Map.put("uid", uid)
    |> Map.put("group_uid", uid)
    |> Map.put("title", anomaly_detection_title(payload, series_key, metric_class))
    |> Map.put_new("type", "ServiceRadar Anomaly")
    |> Map.put_new("type_id", 99)
    |> Map.put("source", "anomaly_detection")
    |> Map.put(
      "dimensions",
      anomaly_detection_finding_dimensions(payload, device_uid, series_key, metric_class)
    )
  end

  defp anomaly_detection_finding_dimensions(payload, device_uid, series_key, metric_class) do
    metric_name = AnomalyDevice.anomaly_detection_metric_name(payload, metric_class)
    resolved_interface = resolve_interface_enrichment(device_uid, payload, false)
    if_index = AnomalyDevice.anomaly_detection_if_index(payload) || resolved_interface.if_index

    %{
      "class_uid" => @ocsf_detection_finding_class_uid,
      "source" => "anomaly_detection",
      "device_uid" => device_uid,
      "device_id" => device_uid,
      "series_key" => series_key,
      "metric_class" => metric_class,
      "metric_name" => metric_name,
      "target_device_ip" => AnomalyDevice.anomaly_detection_target_device_ip(payload),
      "if_index" => if_index,
      "interface_uid" => resolved_interface.interface_uid,
      "interface_name" => resolved_interface.interface_name,
      "resource_label" => AnomalyDevice.anomaly_detection_display_label(payload, series_key),
      "state" => get_in(payload, ["anomaly", "state"]),
      "subject" => get_in(payload, ["anomaly", "subject"]),
      "detector_state" => get_in(payload, ["anomaly", "detector_state"]),
      "score" => get_in(payload, ["anomaly", "score"]),
      "baseline_count" => get_in(payload, ["anomaly", "baseline_count"]),
      "consecutive_anomalous" => get_in(payload, ["anomaly", "consecutive_anomalous"]),
      "signals" => get_in(payload, ["anomaly", "signals"]),
      "sample_value" =>
        get_in(payload, ["anomaly", "sample_value"]) || get_in(payload, ["anomaly", "value"]),
      "observed_at_unix_nano" => get_in(payload, ["anomaly", "observed_at_unix_nano"]),
      "episode_started_at_unix_nano" =>
        get_in(payload, ["anomaly", "episode_started_at_unix_nano"]),
      "episode_ended_at_unix_nano" => get_in(payload, ["anomaly", "episode_ended_at_unix_nano"]),
      "episode_peak_value" => get_in(payload, ["anomaly", "episode_peak_value"]),
      "episode_peak_at_unix_nano" => get_in(payload, ["anomaly", "episode_peak_at_unix_nano"])
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp anomaly_detection_title(payload, series_key, metric_class) do
    metric =
      Fields.first_non_blank([
        AnomalyDevice.anomaly_detection_metric_name(payload, metric_class),
        metric_class
      ]) || "metric"

    label = AnomalyDevice.anomaly_detection_display_label(payload, series_key) || "series"

    "Anomaly detection: #{metric} #{label}"
  end

  defp anomaly_detection_finding_uid(device_uid, series_key, metric_class, detector) do
    # Preserve historical spike identities while separating independent detectors.
    namespace =
      if detector in ["spike", "unknown"],
        do: "anomaly_detection",
        else: "anomaly_detection:" <> detector

    [
      "anomaly",
      "finding",
      "anomaly",
      @ocsf_detection_finding_class_uid,
      namespace,
      device_uid,
      series_key,
      metric_class
    ]
    |> Enum.map_join(":", &to_string/1)
    |> Fields.deterministic_uuid()
  end

  defp anomaly_detection_series_key(payload, device_uid) do
    canonical_key =
      case canonical_anomaly_source_identity(payload, device_uid) do
        %{} = source_identity -> SeriesKey.from_source_identity(source_identity)
        _ -> nil
      end

    case canonical_key do
      key when is_binary(key) and key != "" -> key
      _ -> get_in(payload, ["anomaly", "series_key"])
    end
  end

  defp canonical_anomaly_source_identity(payload, device_uid) do
    source_identity =
      case Map.get(payload, "source_identity") do
        %{} = identity -> identity
        _ -> nil
      end

    if Routing.source_identity_with_producer_key?(source_identity) do
      source_identity
      |> Fields.put_if_missing("metric_class", get_in(payload, ["anomaly", "metric_class"]))
      |> Fields.put_if_missing("metric_name", get_in(payload, ["anomaly", "metric_name"]))
      |> AnomalyDevice.put_canonical_device_id(device_uid)
    end
  end

  defp resolve_interface_enrichment(_device_uid, payload, true) do
    %{
      interface_uid: nil,
      if_index: nil,
      interface_name: get_in(payload, ["anomaly", "interface_name"])
    }
  end

  defp resolve_interface_enrichment(device_uid, payload, false) do
    resolved = AnomalyDevice.resolve_gnmi_interface(device_uid, payload) || %{}

    %{
      interface_uid: Map.get(resolved, :interface_uid),
      if_index: Map.get(resolved, :if_index),
      interface_name: AnomalyDevice.anomaly_detection_interface_name(payload)
    }
  end

  defp maybe_put_non_nil(map, _key, nil), do: map
  defp maybe_put_non_nil(map, key, value), do: Map.put(map, key, value)
end
