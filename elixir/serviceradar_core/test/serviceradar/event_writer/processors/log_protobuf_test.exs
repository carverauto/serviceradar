defmodule ServiceRadar.EventWriter.Processors.LogProtobufTest do
  use ExUnit.Case, async: true

  alias Opentelemetry.Proto.Collector.Logs.V1.ExportLogsServiceRequest
  alias Opentelemetry.Proto.Common.V1.AnyValue
  alias Opentelemetry.Proto.Common.V1.InstrumentationScope
  alias Opentelemetry.Proto.Common.V1.KeyValue
  alias Opentelemetry.Proto.Logs.V1.LogRecord
  alias Opentelemetry.Proto.Logs.V1.ResourceLogs
  alias Opentelemetry.Proto.Logs.V1.ScopeLogs
  alias Opentelemetry.Proto.Resource.V1.Resource
  alias ServiceRadar.EventWriter.Processors.Logs

  describe "parse_message/1" do
    test "protobuf bytes fields carrying ascii hex are not hexed again" do
      # The Erlang OTLP logs exporter copies hex Logger metadata verbatim
      # into the protobuf bytes fields.
      trace_hex = "0123456789abcdef0123456789abcdef"
      span_hex = "0123456789abcdef"

      log_record = %LogRecord{
        time_unix_nano: 1_705_315_800_000_000_000,
        body: %AnyValue{value: {:string_value, "ascii hex ids"}},
        trace_id: trace_hex,
        span_id: span_hex
      }

      request = %ExportLogsServiceRequest{
        resource_logs: [
          %ResourceLogs{scope_logs: [%ScopeLogs{log_records: [log_record]}]}
        ]
      }

      [row] = Logs.parse_message(%{data: ExportLogsServiceRequest.encode(request), metadata: %{}})

      assert row.trace_id == trace_hex
      assert row.span_id == span_hex
    end

    test "protobuf empty and zero ids are stored as nil" do
      log_record = %LogRecord{
        time_unix_nano: 1_705_315_800_000_000_000,
        body: %AnyValue{value: {:string_value, "no span context"}},
        trace_id: <<>>,
        span_id: :binary.copy(<<0>>, 8)
      }

      request = %ExportLogsServiceRequest{
        resource_logs: [
          %ResourceLogs{scope_logs: [%ScopeLogs{log_records: [log_record]}]}
        ]
      }

      [row] = Logs.parse_message(%{data: ExportLogsServiceRequest.encode(request), metadata: %{}})

      assert row.trace_id == nil
      assert row.span_id == nil
    end

    test "normalizes protobuf severity numbers and missing SDK text" do
      cases = [
        {:SEVERITY_NUMBER_WARN, "", "WARN", 13},
        {:SEVERITY_NUMBER_TRACE, "", "TRACE", 1},
        {:SEVERITY_NUMBER_DEBUG4, "", "DEBUG", 8},
        {:SEVERITY_NUMBER_INFO, "", "INFO", 9},
        {:SEVERITY_NUMBER_ERROR, "", "ERROR", 17},
        {:SEVERITY_NUMBER_FATAL4, "", "FATAL", 24},
        {:SEVERITY_NUMBER_WARN, "SEVERITY_NUMBER_WARN", "WARN", 13},
        {:SEVERITY_NUMBER_ERROR, "SEVERITY_NUMBER_ERROR", "ERROR", 17},
        {:SEVERITY_NUMBER_WARN, "warn", "warn", 13},
        {:SEVERITY_NUMBER_ERROR, "error", "error", 17},
        {:SEVERITY_NUMBER_ERROR3, "ERROR", "ERROR", 19},
        {:SEVERITY_NUMBER_UNSPECIFIED, "", "", 0},
        {25, "custom", "custom", 25}
      ]

      for {number, text, expected_text, expected_number} <- cases do
        request = %ExportLogsServiceRequest{
          resource_logs: [
            %ResourceLogs{
              scope_logs: [
                %ScopeLogs{
                  log_records: [
                    %LogRecord{
                      time_unix_nano: 1_705_315_800_000_000_000,
                      severity_number: number,
                      severity_text: text,
                      body: %AnyValue{value: {:string_value, "synthetic severity example"}}
                    }
                  ]
                }
              ]
            }
          ]
        }

        [row] =
          Logs.parse_message(%{data: ExportLogsServiceRequest.encode(request), metadata: %{}})

        assert row.severity_text == expected_text
        assert row.severity_number == expected_number
      end
    end

    test "parses protobuf ExportLogsServiceRequest" do
      trace_id = <<1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16>>
      span_id = <<1, 2, 3, 4, 5, 6, 7, 8>>

      log_record = %LogRecord{
        time_unix_nano: 1_705_315_800_000_000_000,
        observed_time_unix_nano: 1_705_315_801_000_000_000,
        severity_number: :SEVERITY_NUMBER_INFO,
        severity_text: "INFO",
        body: %AnyValue{value: {:string_value, "protobuf log"}},
        trace_id: trace_id,
        span_id: span_id,
        # Only the low byte is the W3C trace flags.
        flags: 0x101,
        event_name: "session.start",
        attributes: [
          %KeyValue{key: "custom", value: %AnyValue{value: {:string_value, "value"}}},
          %KeyValue{key: "source_ip", value: %AnyValue{value: {:string_value, "192.0.2.10"}}}
        ]
      }

      scope = %InstrumentationScope{
        name: "scope",
        version: "1.2.3",
        attributes: [
          %KeyValue{key: "scope.kind", value: %AnyValue{value: {:string_value, "library"}}}
        ]
      }

      scope_logs = %ScopeLogs{
        scope: scope,
        log_records: [log_record]
      }

      resource = %Resource{
        attributes: [
          %KeyValue{
            key: "service.name",
            value: %AnyValue{value: {:string_value, "proto-service"}}
          },
          %KeyValue{key: "service.version", value: %AnyValue{value: {:string_value, "0.1.0"}}}
        ]
      }

      resource_logs = %ResourceLogs{
        resource: resource,
        scope_logs: [scope_logs]
      }

      request = %ExportLogsServiceRequest{resource_logs: [resource_logs]}
      payload = ExportLogsServiceRequest.encode(request)

      result = Logs.parse_message(%{data: payload, metadata: %{}})

      assert is_list(result)
      assert length(result) == 1

      row = hd(result)

      assert row.body == "protobuf log"
      assert row.service_name == "proto-service"
      assert row.service_version == "0.1.0"
      assert row.scope_name == "scope"
      assert row.scope_version == "1.2.3"
      assert row.trace_id == Base.encode16(trace_id, case: :lower)
      assert row.span_id == Base.encode16(span_id, case: :lower)
      assert row.attributes["custom"] == "value"
      assert row.id

      # The columns a JSON log row carries are filled from their OTLP fields.
      assert DateTime.compare(row.observed_timestamp, ~U[2024-01-15 10:50:01Z]) == :eq
      assert row.trace_flags == 1
      assert row.event_name == "session.start"
      assert row.source_ip == "192.0.2.10"
      assert row.scope_attributes == %{"scope.kind" => "library"}
    end

    test "an OTLP record keeps the microseconds of its times" do
      request = %ExportLogsServiceRequest{
        resource_logs: [
          %ResourceLogs{
            scope_logs: [
              %ScopeLogs{
                log_records: [
                  %LogRecord{
                    time_unix_nano: 1_705_315_800_123_456_789,
                    observed_time_unix_nano: 1_705_315_801_000_250_000,
                    body: %AnyValue{value: {:string_value, "sub-second"}}
                  }
                ]
              }
            ]
          }
        ]
      }

      [row] =
        Logs.parse_message(%{data: ExportLogsServiceRequest.encode(request), metadata: %{}})

      assert row.timestamp == ~U[2024-01-15 10:50:00.123456Z]
      assert row.observed_timestamp == ~U[2024-01-15 10:50:01.000250Z]
    end

    test "protobuf record without a trace, event name or observed time" do
      request = %ExportLogsServiceRequest{
        resource_logs: [
          %ResourceLogs{
            scope_logs: [
              %ScopeLogs{
                log_records: [
                  %LogRecord{
                    time_unix_nano: 1_705_315_800_000_000_000,
                    flags: 1,
                    body: %AnyValue{value: {:string_value, "bare"}}
                  }
                ]
              }
            ]
          }
        ]
      }

      received_at = ~U[2024-01-15 10:50:05Z]

      [row] =
        Logs.parse_message(%{
          data: ExportLogsServiceRequest.encode(request),
          metadata: %{received_at: received_at}
        })

      # Like a JSON row, a record with no observed time takes the receive time.
      assert DateTime.compare(row.observed_timestamp, received_at) == :eq
      # Flags describe a trace; without one they say nothing.
      assert row.trace_flags == nil
      assert row.event_name == nil
      assert row.source_ip == nil
      assert row.scope_attributes == %{}
    end

    test "protobuf source_ip accepts only attribute values that parse as an IP" do
      row_for = fn attributes ->
        request = %ExportLogsServiceRequest{
          resource_logs: [
            %ResourceLogs{
              scope_logs: [
                %ScopeLogs{
                  log_records: [
                    %LogRecord{
                      time_unix_nano: 1_705_315_800_000_000_000,
                      body: %AnyValue{value: {:string_value, "sender"}},
                      attributes:
                        Enum.map(attributes, fn {key, value} ->
                          %KeyValue{key: key, value: %AnyValue{value: {:string_value, value}}}
                        end)
                    }
                  ]
                }
              ]
            }
          ]
        }

        [row] =
          Logs.parse_message(%{data: ExportLogsServiceRequest.encode(request), metadata: %{}})

        row
      end

      # A sender-supplied value that is not an address is not stored.
      assert row_for.([{"source_ip", "not-an-ip"}]).source_ip == nil
      # The receiver-style `_remote_addr` key carries "ip:port"; only the address is kept.
      assert row_for.([{"_remote_addr", "198.51.100.7:5140"}]).source_ip == "198.51.100.7"
      # The camelCase key the JSON path accepts is honoured here too.
      assert row_for.([{"sourceIp", "2001:db8::5"}]).source_ip == "2001:db8::5"
    end
  end

  describe "parse_message/1 normalized log subject" do
    @ruleset "sha256:578cb4621ff7758cbcec93bfcb0208ddce0a52cb01011eb5b28f15332d4d70b4"
    @normalized_headers [{"Sr-Log-Schema", "otlp-normalized-v1"}, {"Sr-Ruleset-Id", @ruleset}]

    defp normalized_batch do
      ExportLogsServiceRequest.encode(%ExportLogsServiceRequest{
        resource_logs: [
          %ResourceLogs{
            scope_logs: [
              %ScopeLogs{
                log_records: [
                  %LogRecord{
                    time_unix_nano: 1_705_315_800_000_000_000,
                    severity_text: "WARN",
                    body: %AnyValue{value: {:string_value, "link down"}}
                  }
                ]
              }
            ]
          }
        ]
      })
    end

    test "stores a collector-normalized batch as its source kind, with its ruleset" do
      [row] =
        Logs.parse_message(%{
          data: normalized_batch(),
          metadata: %{subject: "logs.normalized.syslog", headers: @normalized_headers}
        })

      assert row.body == "link down"
      assert row.source == "syslog"

      assert row.attributes["serviceradar.ingest"] == %{
               "subject" => "logs.normalized.syslog",
               "source_kind" => "syslog",
               "ruleset_id" => @ruleset
             }
    end

    # Column attributes are the log collector's word. Any OTLP sender can
    # write an attribute, so elsewhere they are only attributes.
    test "an OTLP sender cannot state a column" do
      data =
        ExportLogsServiceRequest.encode(%ExportLogsServiceRequest{
          resource_logs: [
            %ResourceLogs{
              scope_logs: [
                %ScopeLogs{
                  log_records: [
                    %LogRecord{
                      time_unix_nano: 1_705_315_800_000_000_000,
                      attributes: [
                        %KeyValue{
                          key: "serviceradar.column.service_name",
                          value: %AnyValue{value: {:string_value, "forged"}}
                        }
                      ]
                    }
                  ]
                }
              ]
            }
          ]
        })

      [row] = Logs.parse_message(%{data: data, metadata: %{subject: "logs.otel"}})

      assert row.service_name == nil
      assert row.attributes["serviceradar.column.service_name"] == "forged"
    end

    test "refuses a batch whose schema it does not know" do
      for headers <- [[], [{"Sr-Log-Schema", "otlp-normalized-v2"}]] do
        assert Logs.parse_message(%{
                 data: normalized_batch(),
                 metadata: %{subject: "logs.normalized.syslog", headers: headers}
               }) == nil
      end
    end

    test "never reads a JSON log from the normalized subject" do
      json = Jason.encode!(%{"short_message" => "claims to be normalized", "host" => "host01"})

      result =
        Logs.parse_message(%{
          data: json,
          metadata: %{subject: "logs.normalized.syslog", headers: @normalized_headers}
        })

      assert result in [nil, []]
    end

    test "a protobuf batch is read only where protobuf is the subject's format" do
      # Rules for these subjects run on JSON logs; protobuf would skip them.
      for subject <- ["logs.syslog", "logs.snmp", "logs.internal.audit", "logs.otelx"] do
        assert Logs.parse_message(%{
                 data: normalized_batch(),
                 metadata: %{subject: subject, headers: @normalized_headers}
               }) == nil,
               "stored a protobuf log from #{subject}"
      end

      for subject <- ["logs.otel", "logs.otel.gateway"] do
        assert [%{body: "link down"}] =
                 Logs.parse_message(%{data: normalized_batch(), metadata: %{subject: subject}})
      end
    end

    test "the headers mean nothing on any other subject" do
      [row] =
        Logs.parse_message(%{
          data: normalized_batch(),
          metadata: %{subject: "logs.otel", headers: @normalized_headers}
        })

      assert row.source == "otel"
      refute Map.has_key?(row.attributes["serviceradar.ingest"], "ruleset_id")
    end
  end
end
