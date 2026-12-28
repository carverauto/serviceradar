defmodule ServiceRadar.Ingestion.TelemetryLog do
  @moduledoc "Encodes an enriched SDK log as a single OTLP export request."

  alias Opentelemetry.Proto.Collector.Logs.V1.ExportLogsServiceRequest
  alias Opentelemetry.Proto.Common.V1.InstrumentationScope
  alias Opentelemetry.Proto.Logs.V1.LogRecord
  alias Opentelemetry.Proto.Logs.V1.ResourceLogs
  alias Opentelemetry.Proto.Logs.V1.ScopeLogs
  alias Opentelemetry.Proto.Resource.V1.Resource
  alias ServiceRadar.Ingestion.TelemetryFields

  def encode(log, record) do
    row = %LogRecord{
      time_unix_nano:
        timestamp(
          log["timestamp"] || log["time_unix_nano"] || log["timeUnixNano"],
          record.event_time_unix_nano
        ),
      observed_time_unix_nano:
        timestamp(
          log["observed_timestamp"] || log["observedTimestamp"] ||
            log["observed_time_unix_nano"] || log["observedTimeUnixNano"],
          record.observed_time_unix_nano
        ),
      body: TelemetryFields.value(Map.get(log, "body", log["message"])),
      severity_text: text(log["severity_text"] || log["severityText"] || log["level"]),
      severity_number: number(log["severity_number"] || log["severityNumber"], 24),
      event_name: text(log["event_name"] || log["eventName"]),
      attributes: TelemetryFields.attributes(log["attributes"]),
      trace_id: identifier(log["trace_id"] || log["traceId"], 16),
      span_id: identifier(log["span_id"] || log["spanId"], 8),
      flags: number(log["trace_flags"] || log["traceFlags"] || log["flags"], 4_294_967_295),
      dropped_attributes_count:
        number(log["dropped_attributes_count"] || log["droppedAttributesCount"], 4_294_967_295)
    }

    scope = %ScopeLogs{scope: scope(log), log_records: [row]}
    logs = %ResourceLogs{resource: resource(log), scope_logs: [scope]}
    {:ok, ExportLogsServiceRequest.encode(%ExportLogsServiceRequest{resource_logs: [logs]})}
  rescue
    _ in [ArgumentError, Protobuf.EncodeError] -> {:error, :invalid_otel_log}
  end

  defp resource(log) do
    attrs = as_map(log["resource_attributes"] || log["resourceAttributes"] || log["resource"])

    attrs =
      Enum.reduce(
        [
          {"service.name", "service_name"},
          {"service.version", "service_version"},
          {"service.instance.id", "service_instance_id"},
          {"host.name", "host_name"}
        ],
        attrs,
        fn {key, field}, acc ->
          case log[field] || log[key] do
            v when is_binary(v) and v != "" -> Map.put(acc, key, v)
            _ -> acc
          end
        end
      )

    %Resource{attributes: TelemetryFields.attributes(attrs)}
  end

  defp scope(log) do
    scope = as_map(log["scope"] || log["instrumentation_scope"])

    %InstrumentationScope{
      name: text(log["scope_name"] || log["scopeName"] || scope["name"]),
      version: text(log["scope_version"] || log["scopeVersion"] || scope["version"]),
      attributes: TelemetryFields.attributes(log["scope_attributes"] || scope["attributes"])
    }
  end

  defp as_map(%{} = value), do: value
  defp as_map(_), do: %{}
  defp text(s) when is_binary(s), do: s
  defp text(_), do: ""

  defp identifier(hex, size) when is_binary(hex) and byte_size(hex) == size * 2 do
    case Base.decode16(hex, case: :mixed) do
      {:ok, bytes} -> bytes
      :error -> ""
    end
  end

  defp identifier(_, _), do: ""

  defp timestamp(value, _fallback) when is_integer(value) and value > 0, do: value

  defp timestamp(value, fallback) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _} ->
        max(0, DateTime.to_unix(dt, :nanosecond))

      _ ->
        case Integer.parse(value) do
          {n, ""} when n > 0 and n <= 9_223_372_036_854_775_807 -> n
          _ -> max(fallback, 0)
        end
    end
  end

  defp timestamp(_, fallback), do: max(fallback, 0)
  defp number(n, max) when is_integer(n) and n >= 0 and n <= max, do: n

  defp number(s, max) when is_binary(s) do
    case Integer.parse(s) do
      {n, ""} -> number(n, max)
      _ -> 0
    end
  end

  defp number(_, _), do: 0
end
