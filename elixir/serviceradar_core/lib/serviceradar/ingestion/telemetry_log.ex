defmodule ServiceRadar.Ingestion.TelemetryLog do
  @moduledoc "Encodes an enriched SDK log as a single OTLP export request."

  alias Opentelemetry.Proto.Collector.Logs.V1.ExportLogsServiceRequest
  alias Opentelemetry.Proto.Common.V1.InstrumentationScope
  alias Opentelemetry.Proto.Logs.V1.LogRecord
  alias Opentelemetry.Proto.Logs.V1.ResourceLogs
  alias Opentelemetry.Proto.Logs.V1.ScopeLogs
  alias Opentelemetry.Proto.Resource.V1.Resource
  alias ServiceRadar.Ingestion.TelemetryFields

  @iso_fractional_regex ~r/[.,](\d+)(?:[Zz]|[+-]\d{2}(?::?\d{2})?)$/

  def encode(log, record) do
    row = %LogRecord{
      time_unix_nano: timestamp(log["timestamp"], record.event_time_unix_nano),
      observed_time_unix_nano:
        timestamp(log["observed_timestamp"], record.observed_time_unix_nano),
      body: TelemetryFields.value(Map.get(log, "body")),
      severity_text: text(log["severity_text"]),
      severity_number: number(log["severity_number"], 24),
      event_name: text(log["event_name"]),
      attributes: TelemetryFields.attributes(log["attributes"]),
      trace_id: identifier(log["trace_id"], 16),
      span_id: identifier(log["span_id"], 8),
      flags: number(log["trace_flags"], 4_294_967_295),
      dropped_attributes_count: number(log["dropped_attributes_count"], 4_294_967_295)
    }

    scope = %ScopeLogs{scope: scope(log), log_records: [row]}
    logs = %ResourceLogs{resource: resource(log), scope_logs: [scope]}
    {:ok, ExportLogsServiceRequest.encode(%ExportLogsServiceRequest{resource_logs: [logs]})}
  rescue
    _ in [ArgumentError, Protobuf.EncodeError] -> {:error, :invalid_otel_log}
  end

  defp resource(log) do
    attrs = as_map(log["resource_attributes"])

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
          case log[field] do
            v when is_binary(v) and v != "" -> Map.put(acc, key, v)
            _ -> acc
          end
        end
      )

    %Resource{attributes: TelemetryFields.attributes(attrs)}
  end

  defp scope(log) do
    %InstrumentationScope{
      name: text(log["scope_name"]),
      version: text(log["scope_version"]),
      attributes: TelemetryFields.attributes(log["scope_attributes"])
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
        max(0, DateTime.to_unix(dt, :second) * 1_000_000_000 + iso_fractional_nanos(value))

      _ ->
        case Integer.parse(value) do
          {n, ""} when n > 0 and n <= 9_223_372_036_854_775_807 -> n
          _ -> max(fallback, 0)
        end
    end
  end

  defp timestamp(_, fallback), do: max(fallback, 0)

  defp iso_fractional_nanos(value) do
    case Regex.run(@iso_fractional_regex, value, capture: :all_but_first) do
      [digits] ->
        digits
        |> String.slice(0, 9)
        |> String.pad_trailing(9, "0")
        |> String.to_integer()

      _ ->
        0
    end
  end

  defp number(n, max) when is_integer(n) and n >= 0 and n <= max, do: n
  defp number(_, _), do: 0
end
