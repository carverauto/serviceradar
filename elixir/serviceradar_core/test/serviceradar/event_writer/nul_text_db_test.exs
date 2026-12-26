defmodule ServiceRadar.EventWriter.NulTextDbTest do
  @moduledoc """
  PostgreSQL refuses NUL in text, and a batch is one insert. A record that
  holds NUL is stored with U+FFFD in its place, beside the rest of its batch.
  Events are covered in `nul_text_admission_db_test.exs`.
  """

  use ServiceRadar.DataCase, async: true

  alias Opentelemetry.Proto.Collector.Metrics.V1.ExportMetricsServiceRequest
  alias Opentelemetry.Proto.Common.V1.InstrumentationScope
  alias Opentelemetry.Proto.Metrics.V1.Gauge
  alias Opentelemetry.Proto.Metrics.V1.Metric
  alias Opentelemetry.Proto.Metrics.V1.NumberDataPoint
  alias Opentelemetry.Proto.Metrics.V1.ResourceMetrics
  alias Opentelemetry.Proto.Metrics.V1.ScopeMetrics
  alias ServiceRadar.EventWriter.Processors.Logs
  alias ServiceRadar.EventWriter.Processors.OtelMetrics
  alias ServiceRadar.EventWriter.Processors.OtelTraces
  alias ServiceRadar.Repo

  # Marks the rows of one test, and names its services.
  setup do
    {:ok, scope: "nul-text-#{System.unique_integer([:positive])}"}
  end

  test "logs", %{scope: scope} do
    messages =
      for {body, service, attributes} <- [
            {"a valid", "#{scope}-a", %{"note" => ["kept"]}},
            {"b before\0after", "#{scope}-b\0x", %{"no\0te" => ["be\0fore", 1]}},
            {"c valid", "#{scope}-c", %{"note" => ["kept"]}}
          ] do
        %{
          data:
            Jason.encode!(%{
              "timestamp" => DateTime.to_iso8601(DateTime.utc_now()),
              "severity_text" => "INFO",
              "body" => body,
              "service_name" => service,
              "scope_name" => scope,
              "attributes" => attributes
            }),
          metadata: %{subject: "logs.nul-text-test", received_at: DateTime.utc_now()}
        }
      end

    assert {:ok, 3} = Logs.process_batch(messages)

    %{rows: rows} =
      Repo.query!(
        "SELECT body, service_name, attributes FROM platform.logs WHERE scope_name = $1 ORDER BY body",
        [scope]
      )

    stored =
      for [body, service, attributes] <- rows do
        {body, service, attributes |> Jason.decode!() |> Map.delete("serviceradar.ingest")}
      end

    assert stored == [
             {"a valid", "#{scope}-a", %{"note" => ["kept"]}},
             {"b before\uFFFDafter", "#{scope}-b\uFFFDx", %{"no\uFFFDte" => ["be\uFFFDfore", 1]}},
             {"c valid", "#{scope}-c", %{"note" => ["kept"]}}
           ]
  end

  test "otel_traces", %{scope: scope} do
    start_ns = System.os_time(:nanosecond)

    messages =
      for {name, span_id} <- [
            {"a valid", "00000000000000a1"},
            {"b before\0after", "00000000000000b2"},
            {"c valid", "00000000000000c3"}
          ] do
        %{
          data:
            Jason.encode!(%{
              "timestamp" => DateTime.to_iso8601(DateTime.utc_now()),
              "trace_id" => "0af7651916cd43dd8448eb211c80319c",
              "span_id" => span_id,
              "name" => name,
              "kind" => 2,
              "start_time_unix_nano" => start_ns,
              "end_time_unix_nano" => start_ns + 1_000_000,
              "service_name" => scope,
              "scope_name" => scope
            }),
          metadata: %{subject: "otel.traces.nul-text-test"}
        }
      end

    assert {:ok, 3} = OtelTraces.process_batch(messages)

    %{rows: rows} =
      Repo.query!(
        "SELECT name, span_id FROM platform.otel_traces WHERE scope_name = $1 ORDER BY span_id",
        [scope]
      )

    assert rows == [
             ["a valid", "00000000000000a1"],
             ["b before\uFFFDafter", "00000000000000b2"],
             ["c valid", "00000000000000c3"]
           ]
  end

  test "otel_metric_points", %{scope: scope} do
    messages =
      for name <- ["a_valid", "b_before\0after", "c_valid"] do
        request = %ExportMetricsServiceRequest{
          resource_metrics: [
            %ResourceMetrics{
              scope_metrics: [
                %ScopeMetrics{
                  scope: %InstrumentationScope{name: scope},
                  metrics: [%Metric{name: name, data: {:gauge, gauge()}}]
                }
              ]
            }
          ]
        }

        %{data: ExportMetricsServiceRequest.encode(request), metadata: %{}}
      end

    assert {:ok, 3} = OtelMetrics.process_batch(messages)

    %{rows: rows} =
      Repo.query!(
        "SELECT metric_name FROM platform.otel_metric_points WHERE scope_name = $1 ORDER BY metric_name",
        [scope]
      )

    assert rows == [["a_valid"], ["b_before\uFFFDafter"], ["c_valid"]]
  end

  defp gauge do
    %Gauge{
      data_points: [
        %NumberDataPoint{
          time_unix_nano: System.os_time(:nanosecond),
          value: {:as_double, 3.0}
        }
      ]
    }
  end
end
