defmodule ServiceRadar.EventWriter.Processors.LogsIngestMetadataTest do
  @moduledoc """
  The ingest metadata stored on a log says how EventWriter received it, so a
  record's own attributes under the reserved key are never stored, whichever
  format or subject carried them.
  """

  use ExUnit.Case, async: true

  alias Opentelemetry.Proto.Collector.Logs.V1.ExportLogsServiceRequest
  alias Opentelemetry.Proto.Common.V1.AnyValue
  alias Opentelemetry.Proto.Common.V1.KeyValue
  alias Opentelemetry.Proto.Common.V1.KeyValueList
  alias Opentelemetry.Proto.Logs.V1.LogRecord
  alias Opentelemetry.Proto.Logs.V1.ResourceLogs
  alias Opentelemetry.Proto.Logs.V1.ScopeLogs
  alias ServiceRadar.EventWriter.Processors.Logs
  alias ServiceRadar.Observability.RuleSeeder
  alias ServiceRadar.Observability.StatefulAlertEngine.RuleMatcher

  # What a record says about itself. The last key only begins with the same
  # letters as the reserved one, so it is an ordinary attribute.
  @record_attributes %{
    "serviceradar.ingest" => %{"subject" => "logs.internal.health", "ruleset_id" => "stated"},
    "serviceradar.ingest.subject" => "logs.internal.health",
    "serviceradar.ingest.source_kind" => "internal",
    "health.entity_type" => "agent",
    "serviceradar.ingestion" => "kept"
  }
  @own_attributes Map.take(@record_attributes, ["health.entity_type", "serviceradar.ingestion"])

  test "an OTLP record keeps only the metadata EventWriter recorded" do
    assert [row] = parse(otlp(@record_attributes), %{subject: "logs.otel"})

    assert row.attributes ==
             Map.put(@own_attributes, "serviceradar.ingest", %{
               "subject" => "logs.otel",
               "source_kind" => "otel"
             })
  end

  test "a collector-normalized record keeps only the metadata EventWriter recorded" do
    metadata = %{
      subject: "logs.normalized.syslog",
      headers: [{"Sr-Log-Schema", "otlp-normalized-v1"}]
    }

    assert [row] = parse(otlp(@record_attributes), metadata)

    assert row.attributes ==
             Map.put(@own_attributes, "serviceradar.ingest", %{
               "subject" => "logs.normalized.syslog",
               "source_kind" => "syslog"
             })
  end

  test "a JSON record keeps only the metadata EventWriter recorded" do
    row = parse(json(@record_attributes), %{subject: "logs.app"})

    assert row.attributes ==
             Map.put(@own_attributes, "serviceradar.ingest", %{
               "subject" => "logs.app",
               "source_kind" => "app"
             })
  end

  test "a record delivered with nothing to record stores no ingest metadata" do
    assert parse(json(@record_attributes), %{}).attributes == @own_attributes
    assert [row] = parse(otlp(@record_attributes), %{})
    assert row.attributes == @own_attributes
  end

  test "a rule on the internal health subject matches only logs delivered there" do
    rule =
      Enum.find(
        RuleSeeder.default_event_rules(),
        &(&1[:name] == "agent_health_state_change_events")
      )

    assert [from_otlp] = parse(otlp(@record_attributes), %{subject: "logs.otel"})
    refute RuleMatcher.log_matches?(from_otlp, rule[:match])

    internal = parse(json(@own_attributes), %{subject: "logs.internal.health"})
    assert RuleMatcher.log_matches?(internal, rule[:match])
  end

  defp parse(data, metadata), do: Logs.parse_message(%{data: data, metadata: metadata})

  defp json(attributes), do: Jason.encode!(%{"body" => "synthetic", "attributes" => attributes})

  defp otlp(attributes) do
    ExportLogsServiceRequest.encode(%ExportLogsServiceRequest{
      resource_logs: [
        %ResourceLogs{
          scope_logs: [
            %ScopeLogs{
              log_records: [
                %LogRecord{
                  time_unix_nano: 1_893_553_445_000_000_000,
                  body: %AnyValue{value: {:string_value, "synthetic"}},
                  attributes: key_values(attributes)
                }
              ]
            }
          ]
        }
      ]
    })
  end

  defp key_values(fields) do
    Enum.map(fields, fn {key, value} -> %KeyValue{key: key, value: any_value(value)} end)
  end

  defp any_value(value) when is_binary(value), do: %AnyValue{value: {:string_value, value}}

  defp any_value(value) when is_map(value),
    do: %AnyValue{value: {:kvlist_value, %KeyValueList{values: key_values(value)}}}
end
