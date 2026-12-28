defmodule ServiceRadar.Ingestion.TelemetryForwardingTest do
  use ExUnit.Case, async: false

  alias Opentelemetry.Proto.Collector.Logs.V1.ExportLogsServiceRequest
  alias Opentelemetry.Proto.Common.V1.AnyValue
  alias Opentelemetry.Proto.Common.V1.KeyValue
  alias Opentelemetry.Proto.Common.V1.KeyValueList
  alias Serviceradar.Agent.Addon.V1.TelemetryBatch
  alias Serviceradar.Agent.Addon.V1.TelemetryRecord
  alias Serviceradar.Agent.Addon.V1.TelemetrySource
  alias ServiceRadar.Ingestion.StatusIngestor
  alias ServiceRadar.Ingestion.TelemetryFields
  alias ServiceRadar.Ingestion.TelemetryLog
  alias ServiceRadar.StatusHandler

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

  describe "addon telemetry source" do
    setup do
      original = Application.get_env(:serviceradar_core, StatusHandler, [])

      Application.put_env(:serviceradar_core, StatusHandler,
        addon_telemetry_publisher: {__MODULE__, :stub_publish, [self()]}
      )

      on_exit(fn ->
        if original == [] do
          Application.delete_env(:serviceradar_core, StatusHandler)
        else
          Application.put_env(:serviceradar_core, StatusHandler, original)
        end
      end)

      :ok
    end

    test "publishes OCSF add-on telemetry records to pdns.ocsf with trusted metadata" do
      ocsf_event =
        TelemetryFields.encode!(%{
          "id" => "4cc2b0d9-2f02-437c-83ec-df0d53ebdb47",
          "time" => "2026-06-08T12:00:00Z",
          "class_uid" => 4003,
          "category_uid" => 4,
          "type_uid" => 400_302,
          "activity_id" => 2,
          "severity_id" => 3,
          "metadata" => %{
            "service_radar" => %{
              "addon_id" => "spoofed-addon",
              "agent_id" => "spoofed-agent",
              "gateway_id" => "spoofed-gateway",
              "partition_id" => "spoofed-partition",
              "source_ip" => "203.0.113.1"
            }
          }
        })

      batch =
        TelemetryBatch.encode(%TelemetryBatch{
          source: %TelemetrySource{source_type: "powerdns", source_instance: "ns03"},
          records: [
            %TelemetryRecord{
              event_id: "pdns-event-1",
              observed_time_unix_nano: 1_812_456_000_000_000_000,
              event_time_unix_nano: 1_812_456_000_000_000_000,
              payload_kind: :TELEMETRY_PAYLOAD_KIND_OCSF_EVENT,
              payload: ocsf_event,
              metadata: %{
                "serviceradar.signal_schema.producer_id" => "powerdns",
                "serviceradar.signal_schema.producer_version" => "0.1.0",
                "serviceradar.signal_schema.schema_id" => "com.carverauto.powerdns.dns_activity",
                "serviceradar.signal_schema.schema_version" => "1.0.0",
                "serviceradar.signal_schema.display_contract_id" =>
                  "com.carverauto.powerdns.dns_activity.display",
                "serviceradar.signal_schema.display_contract_version" => "1.0.0",
                "serviceradar.signal_schema.display_contract" =>
                  "display/dns_activity.display.json",
                "serviceradar.signal_schema.signal_type" => "event",
                "serviceradar.signal_schema.payload_kind" => "ocsf_event"
              }
            },
            %TelemetryRecord{
              event_id: "ignored-otel",
              payload_kind: :TELEMETRY_PAYLOAD_KIND_OTEL_LOG,
              payload: "{}"
            }
          ]
        })

      status = %{
        source: "addon:powerdns",
        service_type: "native-addon",
        service_name: "addon-telemetry",
        agent_id: "ns03",
        gateway_id: "gateway-a",
        partition: "prod-east",
        source_ip: "192.0.2.55",
        message: batch
      }

      assert :ok = StatusIngestor.ingest(status)

      assert_receive {:published, "pdns.ocsf", payload}
      assert {:ok, decoded} = TelemetryFields.decode(payload)
      assert decoded["class_uid"] == 4003
      assert decoded["metadata"]["service_radar"]["addon_id"] == "powerdns"
      assert decoded["metadata"]["service_radar"]["agent_id"] == "ns03"
      assert decoded["metadata"]["service_radar"]["gateway_id"] == "gateway-a"
      assert decoded["metadata"]["service_radar"]["partition_id"] == "prod-east"
      assert decoded["metadata"]["service_radar"]["source_ip"] == "192.0.2.55"
      assert decoded["metadata"]["service_radar"]["source_instance"] == "ns03"

      assert decoded["metadata"]["service_radar"]["signal_schema"] == %{
               "producer_id" => "powerdns",
               "producer_version" => "0.1.0",
               "schema_id" => "com.carverauto.powerdns.dns_activity",
               "schema_version" => "1.0.0",
               "display_contract_id" => "com.carverauto.powerdns.dns_activity.display",
               "display_contract_version" => "1.0.0",
               "display_contract" => "display/dns_activity.display.json",
               "signal_type" => "event",
               "payload_kind" => "ocsf_event"
             }

      refute_receive {:published, _subject, _payload}
    end

    test "drops a metric body mislabeled as an OCSF event instead of publishing it to the events plane" do
      # A plugin/addon that tags a metric payload as payload_kind=OCSF_EVENT would
      # otherwise be published verbatim onto the events stream (fj #3788 REC10).
      metric_body =
        TelemetryFields.encode!(%{
          "schema" => "serviceradar.metric.v1",
          "metric_name" => "cpu.usage",
          "value" => 0.91,
          "temporality" => "cumulative",
          "points" => [%{"time_unix_nano" => 1, "value" => 0.91}]
        })

      batch =
        TelemetryBatch.encode(%TelemetryBatch{
          source: %TelemetrySource{source_type: "powerdns", source_instance: "ns03"},
          records: [
            %TelemetryRecord{
              event_id: "mislabeled-metric-1",
              payload_kind: :TELEMETRY_PAYLOAD_KIND_OCSF_EVENT,
              payload: metric_body,
              metadata: %{
                "serviceradar.signal_schema.payload_kind" => "ocsf_event"
              }
            }
          ]
        })

      status = %{
        source: "addon:powerdns",
        service_type: "native-addon",
        service_name: "addon-telemetry",
        agent_id: "ns03",
        gateway_id: "gateway-a",
        partition: "prod-east",
        message: batch
      }

      assert :ok = StatusIngestor.ingest(status)

      # Dropped at the source: nothing reaches any events plane subject.
      refute_receive {:published, _subject, _payload}
    end

    test "strips malformed signal schema references from otherwise valid OCSF records" do
      ocsf_event =
        TelemetryFields.encode!(%{
          "id" => "4cc2b0d9-2f02-437c-83ec-df0d53ebdb48",
          "time" => "2026-06-08T12:00:00Z",
          "class_uid" => 4003,
          "category_uid" => 4,
          "type_uid" => 400_302,
          "activity_id" => 2,
          "severity_id" => 3
        })

      batch =
        TelemetryBatch.encode(%TelemetryBatch{
          source: %TelemetrySource{source_type: "powerdns", source_instance: "ns03"},
          records: [
            %TelemetryRecord{
              event_id: "pdns-event-2",
              observed_time_unix_nano: 1_812_456_000_000_000_000,
              event_time_unix_nano: 1_812_456_000_000_000_000,
              payload_kind: :TELEMETRY_PAYLOAD_KIND_OCSF_EVENT,
              payload: ocsf_event,
              metadata: %{
                "serviceradar.signal_schema.schema_id" => "../bad",
                "serviceradar.signal_schema.schema_version" => "not-semver",
                "serviceradar.signal_schema.display_contract_id" => "bad.display",
                "serviceradar.signal_schema.display_contract_version" => "1.0.0",
                "serviceradar.signal_schema.signal_type" => "event",
                "serviceradar.signal_schema.payload_kind" => "ocsf_event"
              }
            }
          ]
        })

      status = %{
        source: "addon:powerdns",
        service_type: "native-addon",
        service_name: "addon-telemetry",
        agent_id: "ns03",
        gateway_id: "gateway-a",
        partition: "prod-east",
        source_ip: "192.0.2.55",
        message: batch
      }

      assert :ok = StatusIngestor.ingest(status)

      assert_receive {:published, "pdns.ocsf", payload}
      assert {:ok, decoded} = TelemetryFields.decode(payload)
      refute Map.has_key?(decoded["metadata"]["service_radar"], "signal_schema")
    end

    test "publishes non-DNS OCSF add-on events to the generic event stream, not pdns.ocsf" do
      # The PowerDNS transform accepts only DNS Activity.
      ocsf_event =
        TelemetryFields.encode!(%{
          "id" => "6f1c1f0e-8a0b-4e8e-9c33-0d2b4c1a7e10",
          "time" => "2026-06-08T12:00:00Z",
          "class_uid" => 1008,
          "category_uid" => 1,
          "type_uid" => 100_801,
          "activity_id" => 1,
          "severity_id" => 3,
          "message" => "telemetry spool above high-water mark"
        })

      batch =
        TelemetryBatch.encode(%TelemetryBatch{
          source: %TelemetrySource{source_type: "otel-addon", source_instance: "edge-host-01"},
          records: [
            %TelemetryRecord{
              event_id: "otel-spool-event-1",
              observed_time_unix_nano: 1_812_456_000_000_000_000,
              event_time_unix_nano: 1_812_456_000_000_000_000,
              payload_kind: :TELEMETRY_PAYLOAD_KIND_OCSF_EVENT,
              payload: ocsf_event
            }
          ]
        })

      status = %{
        source: "addon:otel-addon",
        service_type: "native-addon",
        service_name: "addon-telemetry",
        agent_id: "edge-agent-01",
        gateway_id: "gateway-a",
        partition: "default",
        source_ip: "192.0.2.60",
        message: batch
      }

      assert :ok = StatusIngestor.ingest(status)

      assert_receive {:published, "events.ocsf.collector.v1", payload}
      refute_receive {:published, _subject, _payload}
      assert {:ok, decoded} = TelemetryFields.decode(payload)
      assert decoded["class_uid"] == 1008
      assert decoded["metadata"]["service_radar"]["addon_id"] == "otel-addon"
      assert decoded["metadata"]["service_radar"]["agent_id"] == "edge-agent-01"
    end

    test "publishes OCSF plugin telemetry records to the generic event stream" do
      ocsf_event =
        TelemetryFields.encode!(%{
          "id" => "4cc2b0d9-2f02-437c-83ec-df0d53ebdb49",
          "time" => "2026-06-08T12:00:00Z",
          "class_uid" => 1008,
          "category_uid" => 1,
          "type_uid" => 100_802,
          "activity_id" => 2,
          "severity_id" => 3
        })

      batch =
        TelemetryBatch.encode(%TelemetryBatch{
          source: %TelemetrySource{source_type: "axis-camera", source_instance: "front-door"},
          records: [
            %TelemetryRecord{
              event_id: "axis-event-1",
              observed_time_unix_nano: 1_812_456_000_000_000_000,
              event_time_unix_nano: 1_812_456_000_000_000_000,
              payload_kind: :TELEMETRY_PAYLOAD_KIND_OCSF_EVENT,
              payload: ocsf_event,
              metadata: %{
                "serviceradar.signal_schema.producer_id" => "axis",
                "serviceradar.signal_schema.producer_version" => "0.1.0",
                "serviceradar.signal_schema.schema_id" => "com.carverauto.axis_camera.event_log",
                "serviceradar.signal_schema.schema_version" => "1.0.0",
                "serviceradar.signal_schema.display_contract_id" =>
                  "com.carverauto.axis_camera.event_log.display",
                "serviceradar.signal_schema.display_contract_version" => "1.0.0",
                "serviceradar.signal_schema.display_contract" =>
                  "display/event_log_activity.display.json",
                "serviceradar.signal_schema.signal_type" => "event",
                "serviceradar.signal_schema.payload_kind" => "ocsf_event"
              }
            }
          ]
        })

      status = %{
        source: "plugin:axis-assignment",
        service_type: "plugin",
        service_name: "plugin-telemetry",
        agent_id: "agent-a",
        gateway_id: "gateway-a",
        partition: "prod-east",
        source_ip: "192.0.2.55",
        message: batch
      }

      assert :ok = StatusIngestor.ingest(status)

      assert_receive {:published, "events.ocsf.collector.v1", payload}
      assert {:ok, decoded} = TelemetryFields.decode(payload)
      assert decoded["metadata"]["service_radar"]["plugin_id"] == "axis-assignment"
      assert decoded["metadata"]["service_radar"]["agent_id"] == "agent-a"
      assert decoded["metadata"]["service_radar"]["source_type"] == "axis-camera"

      assert decoded["metadata"]["service_radar"]["signal_schema"]["schema_id"] ==
               "com.carverauto.axis_camera.event_log"
    end

    test "publishes OTEL plugin telemetry records to the plugin log stream" do
      log =
        TelemetryFields.encode!(%{
          "timestamp" => "2026-06-08T12:00:00Z",
          "severity_text" => "INFO",
          "body" => "camera event received",
          "attributes" => %{"existing" => "kept"}
        })

      batch =
        TelemetryBatch.encode(%TelemetryBatch{
          source: %TelemetrySource{source_type: "axis-camera", source_instance: "front-door"},
          records: [
            %TelemetryRecord{
              event_id: "axis-log-1",
              observed_time_unix_nano: 1_812_456_000_000_000_000,
              event_time_unix_nano: 1_812_456_000_000_000_000,
              payload_kind: :TELEMETRY_PAYLOAD_KIND_OTEL_LOG,
              payload: log,
              metadata: %{
                "serviceradar.signal_schema.producer_id" => "axis",
                "serviceradar.signal_schema.producer_version" => "0.1.0",
                "serviceradar.signal_schema.schema_id" => "com.carverauto.axis_camera.log",
                "serviceradar.signal_schema.schema_version" => "1.0.0",
                "serviceradar.signal_schema.display_contract_id" =>
                  "com.carverauto.axis_camera.log.display",
                "serviceradar.signal_schema.display_contract_version" => "1.0.0",
                "serviceradar.signal_schema.signal_type" => "log",
                "serviceradar.signal_schema.payload_kind" => "otel_log"
              }
            }
          ]
        })

      status = %{
        source: "plugin:axis-assignment",
        service_type: "plugin",
        service_name: "plugin-telemetry",
        agent_id: "agent-a",
        gateway_id: "gateway-a",
        partition: "prod-east",
        source_ip: "192.0.2.55",
        message: batch
      }

      assert :ok = StatusIngestor.ingest(status)

      assert_receive {:published, "logs.otel.plugin", payload}

      assert %ExportLogsServiceRequest{resource_logs: [%{scope_logs: [%{log_records: [log]}]}]} =
               ExportLogsServiceRequest.decode(payload)

      assert log.body.value == {:string_value, "camera event received"}
      assert log.severity_text == "INFO"
      assert log.time_unix_nano == DateTime.to_unix(~U[2026-06-08 12:00:00Z], :nanosecond)
      decoded = %{"attributes" => TelemetryFields.fields(log.attributes)}
      assert decoded["attributes"]["existing"] == "kept"
      assert decoded["attributes"]["service_radar"]["plugin_id"] == "axis-assignment"
      assert decoded["attributes"]["service_radar"]["signal_schema"]["payload_kind"] == "otel_log"
    end

    test "preserves native bytes_value through Core enrichment for events, verdicts, and logs" do
      raw = <<0, 1, 2, 255>>

      ocsf_payload =
        TelemetryFields.encode!(%{
          "class_uid" => 1008,
          "unmapped" => %{"packet" => {:bytes, raw}}
        })

      verdict_payload =
        TelemetryFields.encode!(%{
          "class_uid" => 2004,
          "signal_type" => "prediction",
          "event_type" => "anomaly",
          "anomaly" => %{"series_key" => "synthetic:cpu", "raw_blob" => {:bytes, raw}}
        })

      log_payload =
        TelemetryFields.encode!(%{
          "body" => {:bytes, raw},
          "attributes" => %{"payload_bytes" => {:bytes, raw}}
        })

      batch =
        TelemetryBatch.encode(%TelemetryBatch{
          source: %TelemetrySource{source_type: "addon-bin", source_instance: "host-1"},
          records: [
            %TelemetryRecord{
              event_id: "evt-bytes",
              observed_time_unix_nano: 1_812_456_000_000_000_000,
              event_time_unix_nano: 1_812_456_000_000_000_000,
              payload_kind: :TELEMETRY_PAYLOAD_KIND_OCSF_EVENT,
              payload: ocsf_payload
            },
            %TelemetryRecord{
              event_id: "verdict-bytes",
              observed_time_unix_nano: 1_812_456_000_000_000_000,
              event_time_unix_nano: 1_812_456_000_000_000_000,
              payload_kind: :TELEMETRY_PAYLOAD_KIND_OCSF_EVENT,
              payload: verdict_payload
            },
            %TelemetryRecord{
              event_id: "log-bytes",
              observed_time_unix_nano: 1_812_456_000_000_000_000,
              event_time_unix_nano: 1_812_456_000_000_000_000,
              payload_kind: :TELEMETRY_PAYLOAD_KIND_OTEL_LOG,
              payload: log_payload
            }
          ]
        })

      status = %{
        source: "addon:bin",
        service_type: "native-addon",
        service_name: "addon-telemetry",
        agent_id: "agent-a",
        partition: "site-east",
        message: batch
      }

      assert :ok = StatusIngestor.ingest(status)

      assert_receive {:published, "events.ocsf.collector.v1", encoded_event}
      %KeyValueList{values: event_kvs} = KeyValueList.decode(encoded_event)

      assert %KeyValue{
               value: %AnyValue{
                 value:
                   {:kvlist_value,
                    %KeyValueList{
                      values: [
                        %KeyValue{key: "packet", value: %AnyValue{value: {:bytes_value, ^raw}}}
                      ]
                    }}
               }
             } = Enum.find(event_kvs, &(&1.key == "unmapped"))

      assert_receive {:published, "signals.analytics.predictions.edge." <> _, encoded_verdict}
      %KeyValueList{values: verdict_kvs} = KeyValueList.decode(encoded_verdict)

      %KeyValue{value: %AnyValue{value: {:kvlist_value, %KeyValueList{values: anomaly_kvs}}}} =
        Enum.find(verdict_kvs, &(&1.key == "anomaly"))

      assert %KeyValue{value: %AnyValue{value: {:bytes_value, ^raw}}} =
               Enum.find(anomaly_kvs, &(&1.key == "raw_blob"))

      assert_receive {:published, "logs.otel.addon", encoded_log}

      assert %ExportLogsServiceRequest{
               resource_logs: [%{scope_logs: [%{log_records: [log_record]}]}]
             } = ExportLogsServiceRequest.decode(encoded_log)

      assert log_record.body == %AnyValue{value: {:bytes_value, raw}}

      assert %KeyValue{value: %AnyValue{value: {:bytes_value, ^raw}}} =
               Enum.find(log_record.attributes, &(&1.key == "payload_bytes"))
    end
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

  def stub_publish(subject, payload, pid) when is_pid(pid) do
    send(pid, {:published, subject, payload})
    :ok
  end
end
