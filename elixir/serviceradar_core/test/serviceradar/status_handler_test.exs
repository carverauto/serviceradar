defmodule ServiceRadar.StatusHandlerTest do
  use ExUnit.Case, async: false

  alias Serviceradar.Agent.Addon.V1.TelemetryBatch
  alias Serviceradar.Agent.Addon.V1.TelemetryRecord
  alias Serviceradar.Agent.Addon.V1.TelemetrySource
  alias ServiceRadar.Ingestion.StatusIngestor
  alias ServiceRadar.Ingestion.TelemetryFields
  alias ServiceRadar.Observability.CausalPredictionSubject
  alias ServiceRadar.StatusHandler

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

    defp addon_status_with(records) do
      %{
        source: "addon:powerdns",
        service_type: "native-addon",
        service_name: "addon-telemetry",
        agent_id: "ns03",
        gateway_id: "gateway-a",
        partition: "prod-east",
        source_ip: "192.0.2.55",
        message:
          TelemetryBatch.encode(%TelemetryBatch{
            source: %TelemetrySource{source_type: "powerdns", source_instance: "ns03"},
            records: records
          })
      }
    end

    defp attach_unpublished_counter(name) do
      parent = self()

      :telemetry.attach(
        name,
        [:serviceradar, :status_handler, :addon_telemetry, :unpublished],
        fn _event, measurements, metadata, _config ->
          send(parent, {:unpublished, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(name) end)
    end

    test "an unrecognized payload kind is dropped loudly, not silently" do
      # This was a bare `true -> :ok`. An add-on could ship a new payload kind,
      # have every record discarded, and the service would still report HEALTHY
      # -- indistinguishable from an add-on that produced nothing.
      attach_unpublished_counter("unpublished-unknown")

      status =
        addon_status_with([
          %TelemetryRecord{
            event_id: "unknown-1",
            payload_kind: 4242,
            payload: "{}"
          }
        ])

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert :ok = StatusIngestor.ingest(status)
        end)

      assert_receive {:unpublished, %{count: 1}, %{reason: :unknown_payload_kind}}
      assert log =~ "unrecognized payload kind"
    end

    test "SERVICERADAR_METRICS records are counted, not warned about" do
      # The load-bearing negative control. The Rust add-on SDK sends metrics
      # through StreamTelemetry; the gateway's PluginMetricsPublisher consumes
      # them and the status is STILL forwarded here with those records intact.
      # Treating them as unrecognized would log a warning per metric record from
      # every Rust add-on in the fleet.
      attach_unpublished_counter("unpublished-metrics")

      status =
        addon_status_with([
          %TelemetryRecord{
            event_id: "metric-1",
            payload_kind: :TELEMETRY_PAYLOAD_KIND_SERVICERADAR_METRICS,
            payload: "encoded-metric-batch"
          }
        ])

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert :ok = StatusIngestor.ingest(status)
        end)

      assert_receive {:unpublished, %{count: 1}, %{reason: :handled_elsewhere}}
      refute log =~ "unrecognized payload kind"
    end

    test "OTLP kinds are known-but-elsewhere, not unrecognized" do
      # They ride AddonService.RelayOtlp rather than StreamTelemetry, so they
      # should not appear in a batch -- but "known kind on the wrong path" and
      # "kind core has never heard of" are different faults and the telemetry
      # should be able to tell them apart.
      attach_unpublished_counter("unpublished-otlp")

      status =
        addon_status_with([
          %TelemetryRecord{
            event_id: "otlp-1",
            payload_kind: :TELEMETRY_PAYLOAD_KIND_OTLP_TRACES,
            payload: "encoded-otlp"
          }
        ])

      assert :ok = StatusIngestor.ingest(status)

      assert_receive {:unpublished, %{count: 1}, %{reason: :handled_elsewhere}}
    end

    test "EXTERNAL_TOPOLOGY_V1 is handled off this path without warning and does not block OCSF" do
      attach_unpublished_counter("unpublished-external-topology")

      ocsf_event =
        TelemetryFields.encode!(%{
          "id" => "5cc2b0d9-2f02-437c-83ec-df0d53ebdb48",
          "time" => "2026-11-27T00:00:00Z",
          "class_uid" => 1008,
          "category_uid" => 1,
          "type_uid" => 100_801,
          "activity_id" => 1,
          "severity_id" => 2
        })

      status =
        addon_status_with([
          %TelemetryRecord{
            event_id: "topo-1",
            payload_kind: :TELEMETRY_PAYLOAD_KIND_EXTERNAL_TOPOLOGY_V1,
            payload: ~s({"schema_version":1,"generated_at":"2026-11-27T00:00:00Z"})
          },
          %TelemetryRecord{
            event_id: "topo-numeric",
            payload_kind: 9,
            payload: ~s({"schema_version":1,"generated_at":"2026-11-27T00:00:00Z"})
          },
          %TelemetryRecord{
            event_id: "ocsf-1",
            payload_kind: :TELEMETRY_PAYLOAD_KIND_OCSF_EVENT,
            payload: ocsf_event
          }
        ])

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert :ok = StatusIngestor.ingest(status)
        end)

      assert_receive {:unpublished, %{count: 1},
                      %{
                        reason: :handled_elsewhere,
                        payload_kind: :TELEMETRY_PAYLOAD_KIND_EXTERNAL_TOPOLOGY_V1
                      }}

      assert_receive {:unpublished, %{count: 1},
                      %{
                        reason: :handled_elsewhere,
                        payload_kind: :TELEMETRY_PAYLOAD_KIND_EXTERNAL_TOPOLOGY_V1
                      }}

      assert_receive {:published, "events.ocsf.collector.v1", _payload}
      refute log =~ "unrecognized payload kind"
    end

    test "routes an edge anomaly verdict onto the causal-prediction spine, not the generic OCSF path" do
      verdict_event =
        TelemetryFields.encode!(%{
          "id" => "anomaly:sysmon:cpu:host-a:0:1812456000000000000:anomalous",
          "event_id" => "anomaly:sysmon:cpu:host-a:0:1812456000000000000:anomalous",
          "time" => 1_812_456_000_000,
          "signal_type" => "causal",
          "event_type" => "anomaly",
          "class_uid" => 2004,
          "category_uid" => 2,
          "type_uid" => 200_401,
          "activity_id" => 1,
          "severity_id" => 4,
          "provider" => "anomaly_detection",
          "verdict_source" => "edge-spike",
          "device_uid" => "host-a",
          "anomaly" => %{
            "series_key" => "sysmon:cpu:host-a:0",
            "metric_class" => "cpu",
            "state" => "anomalous",
            "score" => 5.2,
            "reason" => "rolling z-score 5.200 breached 3.000"
          }
        })

      batch =
        TelemetryBatch.encode(%TelemetryBatch{
          source: %TelemetrySource{source_type: "anomaly", source_instance: "host-a"},
          records: [
            %TelemetryRecord{
              event_id: "anomaly-verdict-1",
              observed_time_unix_nano: 1_812_456_000_000_000_000,
              event_time_unix_nano: 1_812_456_000_000_000_000,
              payload_kind: :TELEMETRY_PAYLOAD_KIND_OCSF_EVENT,
              payload: verdict_event,
              metadata: %{
                "serviceradar.signal_schema.producer_id" => "anomaly",
                "serviceradar.signal_schema.producer_version" => "0.3.28",
                "serviceradar.signal_schema.schema_id" =>
                  "com.carverauto.anomaly.detection_finding",
                "serviceradar.signal_schema.schema_version" => "1.0.0",
                "serviceradar.signal_schema.display_contract_id" =>
                  "com.carverauto.anomaly.detection_finding.display",
                "serviceradar.signal_schema.display_contract_version" => "1.1.0",
                "serviceradar.signal_schema.display_contract" =>
                  "display/detection_finding.display.json",
                "serviceradar.signal_schema.signal_type" => "event",
                "serviceradar.signal_schema.payload_kind" => "ocsf_event"
              }
            }
          ]
        })

      status = %{
        source: "addon:anomaly",
        service_type: "native-addon",
        service_name: "addon-telemetry",
        agent_id: "host-a",
        gateway_id: "gateway-a",
        partition: "prod-east",
        source_ip: "192.0.2.55",
        message: batch
      }

      assert :ok = StatusIngestor.ingest(status)

      assert_receive {:published, subject, payload}
      assert String.starts_with?(subject, "signals.analytics.predictions.edge.")
      refute_receive {:published, _other_subject, _payload}

      assert {:ok, decoded} = TelemetryFields.decode(payload)
      assert decoded["signal_type"] == "causal"
      assert decoded["event_type"] == "anomaly"
      assert decoded["class_uid"] == 2004
      assert decoded["verdict_source"] == "edge-spike"
      assert get_in(decoded, ["anomaly", "series_key"]) == "sysmon:cpu:host-a:0"
      assert decoded["metadata"]["service_radar"]["addon_id"] == "anomaly"
      assert decoded["metadata"]["service_radar"]["agent_id"] == "host-a"
      assert decoded["metadata"]["service_radar"]["gateway_id"] == "gateway-a"
      assert decoded["metadata"]["service_radar"]["partition_id"] == "prod-east"
      assert decoded["metadata"]["service_radar"]["source_ip"] == "192.0.2.55"
      assert decoded["metadata"]["service_radar"]["source_type"] == "anomaly"
      assert decoded["metadata"]["service_radar"]["source_instance"] == "host-a"
      assert decoded["metadata"]["service_radar"]["event_id"] == "anomaly-verdict-1"

      assert decoded["metadata"]["service_radar"]["observed_time_unix_nano"] ==
               1_812_456_000_000_000_000

      assert decoded["metadata"]["service_radar"]["event_time_unix_nano"] ==
               1_812_456_000_000_000_000
    end

    test "re-keys an edge verdict to the canonical series_key from source_identity (§3.4b)" do
      source_identity = %{
        "series_key" => "edge-hint-provisional",
        "metric_class" => "snmp.if_octets",
        "metric_name" => "ifHCInOctets",
        "agent_id" => "host-a",
        "host_id" => "",
        "target_device_ip" => "10.0.0.20",
        "partition" => "spoofed-partition",
        "if_index" => 7,
        "tags" => %{"if_alias" => "core *> uplink"}
      }

      # The canonical key derived from attested identity differs from the producer hint, so a
      # passing assertion proves the re-key actually happened (not a pass-through).
      canonical =
        ServiceRadar.Observability.AnomalyDetection.SeriesKey.from_source_identity(
          source_identity,
          partition_id: "prod-east"
        )

      refute canonical == "edge-hint-provisional"

      verdict_event =
        TelemetryFields.encode!(%{
          "id" => "anomaly:edge-hint-provisional:1812456000000000000:anomalous",
          "event_id" => "anomaly:edge-hint-provisional:1812456000000000000:anomalous",
          "time" => 1_812_456_000_000,
          "signal_type" => "causal",
          "event_type" => "anomaly",
          "class_uid" => 2004,
          "category_uid" => 2,
          "type_uid" => 200_401,
          "activity_id" => 1,
          "severity_id" => 4,
          "provider" => "anomaly_detection",
          "verdict_source" => "edge-drift",
          "device_uid" => "host-a",
          "metadata" => %{
            "service_radar" => %{
              "addon_id" => "spoofed-addon",
              "agent_id" => "spoofed-agent",
              "partition_id" => "spoofed-partition"
            }
          },
          "source_identity" => source_identity,
          "anomaly" => %{
            "series_key" => "edge-hint-provisional",
            "metric_class" => "sysmon.cpu",
            "state" => "anomalous",
            "score" => 5.2,
            "reason" => "rolling z-score 5.200 breached 3.000"
          }
        })

      batch =
        TelemetryBatch.encode(%TelemetryBatch{
          source: %TelemetrySource{source_type: "anomaly", source_instance: "host-a"},
          records: [
            %TelemetryRecord{
              event_id: "anomaly-verdict-rekey-1",
              observed_time_unix_nano: 1_812_456_000_000_000_000,
              event_time_unix_nano: 1_812_456_000_000_000_000,
              payload_kind: :TELEMETRY_PAYLOAD_KIND_OCSF_EVENT,
              payload: verdict_event,
              metadata: %{
                "serviceradar.signal_schema.producer_id" => "anomaly",
                "serviceradar.signal_schema.producer_version" => "0.3.28",
                "serviceradar.signal_schema.schema_id" =>
                  "com.carverauto.anomaly.detection_finding",
                "serviceradar.signal_schema.schema_version" => "1.0.0",
                "serviceradar.signal_schema.display_contract_id" =>
                  "com.carverauto.anomaly.detection_finding.display",
                "serviceradar.signal_schema.display_contract_version" => "1.1.0",
                "serviceradar.signal_schema.display_contract" =>
                  "display/detection_finding.display.json",
                "serviceradar.signal_schema.signal_type" => "event",
                "serviceradar.signal_schema.payload_kind" => "ocsf_event"
              }
            }
          ]
        })

      status = %{
        source: "addon:anomaly",
        service_type: "native-addon",
        service_name: "addon-telemetry",
        agent_id: "host-a",
        gateway_id: "gateway-a",
        partition: "prod-east",
        source_ip: "192.0.2.55",
        message: batch
      }

      assert :ok = StatusIngestor.ingest(status)

      assert_receive {:published, subject, payload}
      assert subject == CausalPredictionSubject.edge(canonical)
      refute subject =~ ".10.0.0.20"
      refute subject =~ "*"
      refute subject =~ ">"
      refute subject =~ " "

      assert {:ok, decoded} = TelemetryFields.decode(payload)
      # Persisted under the canonical key (both the anomaly block and the carried
      # source_identity), not the provisional producer hint.
      assert get_in(decoded, ["anomaly", "series_key"]) == canonical
      assert get_in(decoded, ["source_identity", "series_key"]) == canonical
      assert decoded["source_identity"]["partition"] == "spoofed-partition"
      assert decoded["metadata"]["service_radar"]["addon_id"] == "anomaly"
      assert decoded["metadata"]["service_radar"]["agent_id"] == "host-a"
      assert decoded["metadata"]["service_radar"]["partition_id"] == "prod-east"

      assert decoded["metadata"]["service_radar"]["signal_schema"]["schema_id"] ==
               "com.carverauto.anomaly.detection_finding"

      assert canonical =~ "partition=#{Base.encode16("prod-east", case: :lower)}"
      refute canonical =~ Base.encode16("spoofed-partition", case: :lower)
      refute_receive {:published, _other_subject, _payload}
    end

    test "ignores malformed add-on telemetry messages without crashing" do
      status = %{
        source: "addon:powerdns",
        service_type: "native-addon",
        service_name: "addon-telemetry",
        agent_id: "agent-a",
        partition: "prod-east",
        message: <<255, 255, 255, 255>>
      }

      assert {:error, :addon_telemetry_decode_failed} = StatusIngestor.ingest(status)
    end

    test "package telemetry publish failures stay best-effort unless transport errors are requested" do
      attempts = :counters.new(1, [:atomics])

      Application.put_env(:serviceradar_core, StatusHandler,
        addon_telemetry_publisher: fn _subject, _payload ->
          :counters.add(attempts, 1, 1)
          {:error, :not_connected}
        end
      )

      status =
        addon_status_with([
          %TelemetryRecord{
            payload_kind: :TELEMETRY_PAYLOAD_KIND_OCSF_EVENT,
            payload: TelemetryFields.encode!(%{"class_uid" => 4003, "message" => "one"})
          },
          %TelemetryRecord{
            payload_kind: :TELEMETRY_PAYLOAD_KIND_OTEL_LOG,
            payload: TelemetryFields.encode!(%{"body" => "two"})
          }
        ])

      assert :ok = StatusIngestor.ingest(status)
      assert :counters.get(attempts, 1) == 2

      :counters.put(attempts, 1, 0)

      assert {:error, :not_connected} =
               StatusIngestor.ingest(status, return_transport_errors: true)

      assert :counters.get(attempts, 1) == 1
    end

    test "an anomaly verdict publish failure stays best-effort unless transport errors are requested" do
      attempts = :counters.new(1, [:atomics])

      Application.put_env(:serviceradar_core, StatusHandler,
        addon_telemetry_publisher: fn _subject, _payload ->
          :counters.add(attempts, 1, 1)
          {:error, :not_connected}
        end
      )

      status =
        addon_status_with([
          %TelemetryRecord{
            payload_kind: :TELEMETRY_PAYLOAD_KIND_OCSF_EVENT,
            payload:
              TelemetryFields.encode!(%{
                "class_uid" => 2004,
                "signal_type" => "causal",
                "event_type" => "anomaly",
                "anomaly" => %{"series_key" => "sysmon:cpu:host-a:0"}
              })
          },
          %TelemetryRecord{
            payload_kind: :TELEMETRY_PAYLOAD_KIND_OTEL_LOG,
            payload: TelemetryFields.encode!(%{"body" => "after-verdict"})
          }
        ])

      assert :ok = StatusIngestor.ingest(status)
      assert :counters.get(attempts, 1) == 2

      :counters.put(attempts, 1, 0)

      assert {:error, :not_connected} =
               StatusIngestor.ingest(status, return_transport_errors: true)

      assert :counters.get(attempts, 1) == 1

      test_pid = self()

      Application.put_env(:serviceradar_core, StatusHandler,
        addon_telemetry_publisher: fn subject, payload ->
          send(test_pid, {:published, subject, payload})
          :ok
        end
      )

      assert :ok = StatusIngestor.ingest(status, return_transport_errors: true)

      assert_receive {:published, subject, payload}
      assert String.starts_with?(subject, "signals.analytics.predictions.edge.")
      assert {:ok, decoded} = TelemetryFields.decode(payload)
      assert decoded["event_type"] == "anomaly"
      assert_receive {:published, "logs.otel.addon", _log}
    end
  end

  def stub_publish(subject, payload, fun) when is_function(fun, 2), do: fun.(subject, payload)

  def stub_publish(subject, payload, pid) when is_pid(pid) do
    send(pid, {:published, subject, payload})
    :ok
  end
end
