defmodule ServiceRadar.EventWriter.Processors.AnalyticsSignals.Anomaly do
  @moduledoc false

  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.AnomalyDevice
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.AnomalyMetadata
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.Fields
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.Schema
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.Severity

  @schema_version Schema.schema_version()

  @ocsf_detection_finding_class_uid Schema.ocsf_detection_finding_class_uid()

  @ocsf_findings_category_uid Schema.ocsf_findings_category_uid()

  @ocsf_detection_finding_type_uid Schema.ocsf_detection_finding_type_uid()

  @ocsf_create_activity_id Schema.ocsf_create_activity_id()
  @legacy_anomaly_class1008_env "SERVICERADAR_ANOMALY_LEGACY_CLASS1008"
  # Anomaly lifecycle states that represent a CONFIRMED-open anomaly (surface the
  # finding) versus its resolution (surface the clear so downstream alert state
  # machines can close it). Every other anomaly.state value (pending_anomaly, clean,
  # none, insufficient_baseline) is an unconfirmed breadcrumb and is withheld.
  @anomaly_open_states [
    "anomalous",
    "anomaly_open",
    "anomaly_update",
    "anomaly_drift",
    "anomaly_drift_open",
    "anomaly_drift_update"
  ]
  @anomaly_clear_states [
    "anomaly_clear",
    "anomaly_drift_clear",
    "clear",
    "cleared",
    "inactive",
    "resolved",
    "closed"
  ]
  @anomaly_pending_detector_state "pending_anomaly"

  def build_anomaly_detection_finding_row(normalized, payload, raw_data, metadata) do
    # A. Consumer backstop gate (primary, producer-version-independent). A
    # prediction-anomaly breadcrumb is surfaced as an OCSF Detection Finding ONLY
    # once the detector has CONFIRMED the anomaly. An UNCONFIRMED pending breadcrumb
    # (detector_state "pending_anomaly", a lifecycle state outside the confirmed/open
    # set, or fewer consecutive breaching slots than the producer's confirm_slots) is
    # withheld so a stale add-on that emits pre-confirmation cannot raise a
    # High-severity event. Mirrors the seasonal worker `surfaces?` contract
    # (observability/seasonal_disposition/worker.ex). Capacity forecasts and
    # anomaly_clear resolutions are never gated here (see anomaly_finding_unconfirmed?/2).
    if anomaly_finding_unconfirmed?(normalized, payload) do
      anomaly_detection_unconfirmed_telemetry(payload)
      nil
    else
      build_confirmed_anomaly_detection_finding_row(normalized, payload, raw_data, metadata)
    end
  end

  defp build_confirmed_anomaly_detection_finding_row(normalized, payload, _raw_data, metadata) do
    # B(i). Confirmation-aware severity (defense-in-depth behind the A gate): a
    # pending breadcrumb that ever reaches row-build is clamped to Informational/Low,
    # regardless of the producer's severity_id.
    severity_id = anomaly_detection_severity_id(normalized, payload)
    # Resolve the canonical device uid once and thread it through every consumer
    # (device.uid, metadata.service_radar.device_uid, finding_info dimensions, and
    # the deterministic finding_uid) so the re-key stays coherent and we pay at
    # most one (cache-backed) correlation lookup per row.
    case AnomalyDevice.anomaly_detection_device_uid(payload) do
      {:withhold, reason} ->
        AnomalyDevice.anomaly_detection_withheld_telemetry(payload, reason)
        nil

      device_uid ->
        %{
          id: Ecto.UUID.dump!(normalized["event_identity"]),
          time: normalized["event_time"],
          class_uid: @ocsf_detection_finding_class_uid,
          category_uid: @ocsf_findings_category_uid,
          type_uid: @ocsf_detection_finding_type_uid,
          activity_id: @ocsf_create_activity_id,
          activity_name: "Create",
          severity_id: severity_id,
          severity: Severity.severity_name(severity_id),
          message: AnomalyMetadata.anomaly_detection_message(payload),
          status_id: nil,
          status: payload["status"] || payload["finding_status"] || "open",
          status_code: nil,
          status_detail: payload["status_detail"],
          metadata: AnomalyMetadata.anomaly_detection_metadata(normalized, payload, device_uid),
          observables: [],
          trace_id: nil,
          span_id: nil,
          actor: %{},
          device: AnomalyDevice.anomaly_detection_device(device_uid),
          src_endpoint: %{},
          dst_endpoint: %{},
          log_name: metadata[:subject],
          log_provider: payload["provider"] || payload["source"] || "anomaly_detection",
          log_level: payload["level"],
          log_version: payload["version"] || @schema_version,
          unmapped: payload,
          raw_data: nil,
          created_at: DateTime.utc_now()
        }
    end
  end

  def anomaly_detection_signal?(normalized, payload) when is_map(normalized) do
    anomaly_detection_signal?(
      normalized["signal_type"],
      normalized["event_type"],
      payload
    )
  end

  def anomaly_detection_signal?(signal_type, event_type, payload) when is_map(payload) do
    anomaly_shaped? = Fields.anomaly_shaped_payload?(payload, event_type)

    if legacy_anomaly_class1008_enabled?() do
      signal_type == "prediction" and anomaly_shaped?
    else
      anomaly_shaped?
    end
  end

  def anomaly_detection_signal?(_, _, _), do: false

  defp legacy_anomaly_class1008_enabled? do
    @legacy_anomaly_class1008_env
    |> System.get_env("")
    |> normalize_env_truthy?()
  end

  defp normalize_env_truthy?(value) when is_binary(value) do
    value
    |> String.trim()
    |> String.downcase()
    |> Kernel.in(["1", "true", "yes", "on"])
  end

  defp normalize_env_truthy?(_value), do: false

  # A. Confirmation backstop. True when an anomaly-detection finding is an UNCONFIRMED
  # pending breadcrumb that must NOT be surfaced as an OCSF event. Capacity-forecast
  # verdicts (no anomaly lifecycle) and anomaly resolutions (anomaly_clear, so a
  # previously-confirmed finding can be closed downstream) always surface.
  defp anomaly_finding_unconfirmed?(normalized, payload) do
    cond do
      AnomalyMetadata.capacity_forecast_signal?(normalized, payload) -> false
      not is_map(payload["anomaly"]) -> false
      Severity.anomaly_pending_reason?(payload) -> true
      anomaly_clear_finding?(payload) -> false
      true -> not anomaly_finding_confirmed?(payload)
    end
  end

  defp anomaly_clear_finding?(payload) do
    get_in(payload, ["anomaly", "state"]) in @anomaly_clear_states or
      get_in(payload, ["anomaly", "detector_state"]) in @anomaly_clear_states
  end

  defp anomaly_finding_confirmed?(payload) do
    detector_state = get_in(payload, ["anomaly", "detector_state"])
    state = get_in(payload, ["anomaly", "state"])

    detector_state != @anomaly_pending_detector_state and
      state in @anomaly_open_states and
      not anomaly_consecutive_below_confirm?(payload)
  end

  # Only treat the slot count as disqualifying when the producer reported BOTH the
  # observed consecutive count AND its confirm_slots threshold — we must not assume a
  # default threshold against a producer that may be tuned lower (we would wrongly drop
  # a legitimately confirmed finding). Absent confirm_slots, detector_state/state are
  # the authoritative confirmation signals.
  defp anomaly_consecutive_below_confirm?(payload) do
    with consecutive when is_integer(consecutive) <-
           get_in(payload, ["anomaly", "consecutive_anomalous"]),
         confirm_slots when is_integer(confirm_slots) and confirm_slots > 0 <-
           get_in(payload, ["anomaly", "confirm_slots"]) do
      consecutive < confirm_slots
    else
      _ -> false
    end
  end

  def anomaly_detection_severity_id(normalized, payload) do
    severity_id = normalized["severity_id"] || 0

    severity_id
    |> Severity.maybe_cap_pending_anomaly_severity(payload)
    |> Severity.maybe_cap_edge_drift_severity(payload)
    |> then(fn severity_id ->
      if anomaly_finding_unconfirmed?(normalized, payload) do
        min(severity_id, 2)
      else
        severity_id
      end
    end)
  end

  defp anomaly_detection_unconfirmed_telemetry(payload) do
    :telemetry.execute(
      [:serviceradar, :event_writer, :anomaly_detection, :unconfirmed_skipped],
      %{count: 1},
      %{
        metric_class: get_in(payload, ["anomaly", "metric_class"]),
        detector_state: get_in(payload, ["anomaly", "detector_state"]),
        state: get_in(payload, ["anomaly", "state"]),
        consecutive_anomalous: get_in(payload, ["anomaly", "consecutive_anomalous"]),
        verdict_source: payload["verdict_source"]
      }
    )
  end
end
