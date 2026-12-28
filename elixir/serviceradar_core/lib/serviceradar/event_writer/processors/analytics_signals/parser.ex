defmodule ServiceRadar.EventWriter.Processors.AnalyticsSignals.Parser do
  @moduledoc false

  alias ServiceRadar.EventWriter.FieldParser
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.Anomaly
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.Fields
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.Routing
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.Schema
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.Severity
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.Vulnerability

  require Logger

  @schema_version Schema.schema_version()
  @max_grouped_contexts 32

  def parse_components(%{data: data, metadata: metadata}) do
    with {:ok, payload, raw_data} <- decode_payload(data, metadata),
         {:ok, normalized} <- normalize_payload(payload, metadata, data) do
      %{
        normalized: normalized,
        payload: payload,
        raw_data: raw_data,
        metadata: metadata
      }
    else
      _ ->
        Logger.debug("Failed to parse causal signal payload", subject: metadata[:subject])
        nil
    end
  end

  def parse_components(_), do: nil

  # Collector wire data belongs to the Rust telemetry writer. Only the
  # internal lifecycle and SIEM subjects carry JSON for this processor.
  defp decode_payload(data, %{subject: subject}) when is_binary(data) and is_binary(subject) do
    with true <- String.starts_with?(subject, ["signals.analytics.", "siem.events."]),
         {:ok, decoded} when is_map(decoded) <- Jason.decode(data) do
      {payload, raw_data} = FieldParser.clean_payload(decoded, data)
      {:ok, payload, raw_data}
    else
      _ -> {:error, :invalid_payload}
    end
  end

  defp decode_payload(_data, _metadata), do: {:error, :invalid_payload}

  defp normalize_payload(payload, metadata, raw_data) when is_map(payload) do
    subject = metadata[:subject] || ""

    signal_type = infer_signal_type(subject, payload)
    event_type = infer_event_type(payload)

    severity_id =
      cond do
        Routing.hostile_ioc_exposure_signal?(signal_type, event_type, payload) ->
          5

        Routing.inventory_vulnerability_signal?(signal_type, event_type, payload) ->
          Severity.cvss_severity_id(payload) || Severity.normalize_severity(payload)

        true ->
          Severity.normalize_severity(payload)
      end

    grouped_contexts =
      payload
      |> Routing.grouped_contexts()
      |> Routing.maybe_add_inventory_vulnerability_contexts(signal_type, event_type, payload)

    routing_correlation = Routing.routing_correlation(payload)

    domains =
      payload
      |> Routing.signal_domains(signal_type)
      |> Routing.maybe_inventory_vulnerability_domains(signal_type, event_type, payload)
      |> Routing.maybe_hostile_ioc_exposure_domains(signal_type, event_type, payload)

    {primary_domain, precedence_rank} = Routing.primary_domain(domains)
    truncated_contexts = Enum.take(grouped_contexts, @max_grouped_contexts)
    contexts_truncated = length(grouped_contexts) > length(truncated_contexts)

    event_time =
      payload["timestamp"] ||
        payload["time"] ||
        payload["event_time"] ||
        payload["time_received_ns"] ||
        metadata[:received_at]

    envelope = %{
      "schema_version" => @schema_version,
      "signal_type" => signal_type,
      "event_type" => event_type,
      "severity_id" => severity_id,
      "source" => Routing.normalize_source(payload, subject),
      "source_identity" => Routing.source_identity(payload),
      "event_identity" => Fields.stable_event_identity(subject, payload, raw_data),
      "event_time" => Fields.normalize_time(event_time, subject),
      "routing_correlation" => routing_correlation,
      "grouped_contexts" => truncated_contexts,
      "signal_domains" => domains,
      "primary_domain" => primary_domain,
      "explainability" => %{
        "source_signal_refs" => Routing.source_signal_refs(payload),
        "context_ids" => Enum.map(truncated_contexts, & &1["id"]),
        "routing_topology_keys" => routing_correlation["topology_keys"],
        "primary_domain" => primary_domain,
        "precedence_rank" => precedence_rank
      },
      "guardrails" => %{
        "max_grouped_contexts" => @max_grouped_contexts,
        "contexts_truncated" => contexts_truncated,
        "input_context_count" => length(grouped_contexts),
        "applied_context_count" => length(truncated_contexts)
      }
    }

    {:ok, envelope}
  end

  defp normalize_payload(_, _, _), do: {:error, :invalid_payload}

  defp infer_event_type(payload) do
    Fields.normalize_event_type(payload["event_type"] || payload["eventType"])
  end

  def build_ocsf_event_row(normalized, payload, raw_data, metadata) do
    cond do
      Routing.inventory_vulnerability_signal?(normalized, payload) ->
        Vulnerability.build_inventory_vulnerability_finding_row(
          normalized,
          payload,
          raw_data,
          metadata
        )

      Routing.hostile_ioc_exposure_signal?(normalized, payload) ->
        Vulnerability.build_hostile_ioc_exposure_finding_row(
          normalized,
          payload,
          raw_data,
          metadata
        )

      Anomaly.anomaly_detection_signal?(normalized, payload) ->
        Anomaly.build_anomaly_detection_finding_row(normalized, payload, raw_data, metadata)

      true ->
        build_causal_signal_event_row(normalized, payload, raw_data, metadata)
    end
  end

  defp build_causal_signal_event_row(normalized, payload, raw_data, metadata) do
    severity_id = normalized["severity_id"]
    signal_type = normalized["signal_type"]
    event_identity = normalized["event_identity"]

    %{
      id: Ecto.UUID.dump!(event_identity),
      time: normalized["event_time"],
      class_uid: 1008,
      category_uid: 1,
      type_uid: type_uid_for(signal_type),
      activity_id: 1,
      activity_name: "Causal Signal",
      severity_id: severity_id,
      severity: Severity.severity_name(severity_id),
      message: payload["message"] || payload["description"] || "#{signal_type} causal signal",
      status_id: nil,
      status: nil,
      status_code: nil,
      status_detail: nil,
      metadata: normalized,
      observables: [],
      trace_id: nil,
      span_id: nil,
      actor: %{},
      device: normalize_device(payload),
      src_endpoint: Fields.normalize_src_endpoint(payload),
      dst_endpoint: %{},
      log_name: metadata[:subject],
      log_provider: payload["provider"] || payload["source"] || "external",
      log_level: payload["level"],
      log_version: payload["version"] || @schema_version,
      unmapped: payload,
      raw_data: Fields.normalize_raw_data(raw_data),
      created_at: DateTime.utc_now()
    }
  end

  defp infer_signal_type(subject, payload) when is_map(payload) do
    subject = if is_binary(subject), do: subject, else: ""

    cond do
      is_binary(payload["signal_type"]) -> String.downcase(payload["signal_type"])
      String.starts_with?(subject, "siem.events.") -> "siem"
      true -> "unknown"
    end
  end

  defp type_uid_for("siem"), do: 100_812
  defp type_uid_for("inventory"), do: 100_813
  defp type_uid_for(_), do: 100_810

  defp normalize_device(payload) do
    device_id =
      payload["device_id"] || payload["deviceId"] || payload["router_id"] ||
        payload["router_addr"]

    if is_binary(device_id) and device_id != "" do
      %{"uid" => device_id}
    else
      %{}
    end
  end
end
