defmodule ServiceRadar.Ingestion.TelemetryCodecTest do
  use ExUnit.Case, async: true

  alias Opentelemetry.Proto.Collector.Logs.V1.ExportLogsServiceRequest
  alias Opentelemetry.Proto.Common.V1.AnyValue
  alias Serviceradar.Agent.Addon.V1.TelemetryRecord
  alias ServiceRadar.Ingestion.TelemetryFields
  alias ServiceRadar.Ingestion.TelemetryLog

  @moduletag :db_free

  test "OTLP export matches the telemetry writer's synthetic log fixture" do
    log = %{
      "body" => "synthetic log",
      "service_name" => "example",
      "severity_text" => "INFO",
      "severity_number" => 9,
      "attributes" => %{"cached" => false}
    }

    record = %TelemetryRecord{
      event_time_unix_nano: 1_750_000_000_123_000_000,
      observed_time_unix_nano: 1_750_000_000_456_000_000
    }

    assert {:ok, bytes} = TelemetryLog.encode(log, record)

    assert Base.encode16(bytes, case: :lower) ==
             "0a5c0a1b0a190a0c736572766963652e6e616d6512090a076578616d706c65" <>
               "123d0a00123909c0d4436cba3f491810091a04494e464f2a0f0a0d73796e74" <>
               "6865746963206c6f67320c0a06636163686564120210005900021d80ba3f4918"
  end

  test "TelemetryLog preserves all nine nanosecond digits for ISO timestamps and ignores unsupported aliases" do
    record = %TelemetryRecord{
      event_time_unix_nano: 1_750_000_000_000_000_001,
      observed_time_unix_nano: 1_750_000_000_000_000_002
    }

    assert {:ok, exact_bytes} =
             TelemetryLog.encode(
               %{
                 "timestamp" => "2026-06-08T12:00:00.123456789Z",
                 "observed_timestamp" => "2026-06-08T14:00:00.987654321+02:00",
                 "body" => "nanosecond log",
                 "severity_text" => "WARN",
                 "severity_number" => 13,
                 "trace_id" => "0102030405060708090a0b0c0d0e0f10",
                 "span_id" => "0102030405060708",
                 "trace_flags" => 1,
                 "scope_name" => "sdk.scope",
                 "scope_version" => "1.0.0"
               },
               record
             )

    assert %ExportLogsServiceRequest{
             resource_logs: [%{scope_logs: [%{scope: scope, log_records: [log]}]}]
           } = ExportLogsServiceRequest.decode(exact_bytes)

    base_sec = DateTime.to_unix(~U[2026-06-08 12:00:00Z], :second)
    assert log.time_unix_nano == base_sec * 1_000_000_000 + 123_456_789
    assert log.observed_time_unix_nano == base_sec * 1_000_000_000 + 987_654_321
    assert scope.name == "sdk.scope"
    assert scope.version == "1.0.0"

    assert {:ok, alias_bytes} =
             TelemetryLog.encode(
               %{
                 "timeUnixNano" => 1_800_000_000_000_000_000,
                 "observedTimestamp" => "2026-06-08T12:00:00.123456789Z",
                 "message" => "ignored shorthand",
                 "level" => "ERROR",
                 "severityText" => "FATAL",
                 "severityNumber" => 21,
                 "eventName" => "ignored.event",
                 "traceId" => "0102030405060708090a0b0c0d0e0f10",
                 "spanId" => "0102030405060708",
                 "traceFlags" => 1,
                 "resourceAttributes" => %{"service.name" => "ignored-svc"},
                 "scopeName" => "ignored-scope"
               },
               record
             )

    assert %ExportLogsServiceRequest{
             resource_logs: [
               %{
                 resource: resource,
                 scope_logs: [%{scope: empty_scope, log_records: [fallback_log]}]
               }
             ]
           } = ExportLogsServiceRequest.decode(alias_bytes)

    assert fallback_log.time_unix_nano == record.event_time_unix_nano
    assert fallback_log.observed_time_unix_nano == record.observed_time_unix_nano
    assert fallback_log.body == %AnyValue{value: nil}
    assert fallback_log.severity_text == ""
    assert fallback_log.severity_number == :SEVERITY_NUMBER_UNSPECIFIED
    assert fallback_log.event_name == ""
    assert fallback_log.trace_id == ""
    assert fallback_log.span_id == ""
    assert fallback_log.flags == 0
    assert resource.attributes == []
    assert empty_scope.name == ""
  end

  test "the native SDK frame decodes without a text or numeric conversion and enforces nesting depth 32" do
    assert {:ok, %{"id" => "a"}} =
             TelemetryFields.decode(<<10, 9, 10, 2, "id", 18, 3, 10, 1, "a">>)

    assert {:error, :invalid_field_list} = TelemetryFields.decode(~s({"id":"a"}))
    assert {:error, :invalid_field_list} = TelemetryFields.decode(<<10, 9, 10, 2, "id">>)

    nested = fn depth ->
      Enum.reduce(1..depth, "leaf", fn i, acc -> %{"l#{i}" => acc} end)
    end

    assert {:ok, _} = TelemetryFields.decode(TelemetryFields.encode!(nested.(32)))

    assert {:error, :invalid_field_list} =
             TelemetryFields.decode(TelemetryFields.encode!(nested.(33)))
  end
end
