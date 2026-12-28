defmodule ServiceRadar.EventWriter.Processors.AnalyticsSignalsSnmpTest do
  use ServiceRadar.DataCase, async: false

  import ServiceRadar.TestSupport.AnalyticsSignalFixtures

  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals

  defp attach_withheld_anomaly_telemetry(test_pid \\ self()) do
    handler_id = {__MODULE__, :withheld_anomaly, make_ref()}

    :telemetry.attach(
      handler_id,
      [:serviceradar, :event_writer, :anomaly_detection, :withheld],
      fn event, measurements, metadata, _config ->
        send(test_pid, {:withheld_anomaly, event, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  describe "parse_message/1" do
    test "uses SNMP target IP as anomaly device identity when polling agent reports verdict" do
      target_ip = "10.0.0.20"
      target_device_uid = "sr:snmp-target-10-0-0-20"

      seed_snmp_metric_resolution(
        %{
          target_device_ip: target_ip,
          ip: target_ip,
          metric_name: "ifHCInOctets",
          if_index: 7
        },
        target_device_uid
      )

      payload = %{
        "event_id" => "snmp-target-anomaly",
        "signal_type" => "prediction",
        "event_type" => "anomaly",
        "class_uid" => 2004,
        "time" => 1_812_456_000_000,
        "severity_id" => 4,
        "device_uid" => "agent-ns03",
        "agent_id" => "agent-ns03",
        "target_device_ip" => target_ip,
        "anomaly" => %{
          "series_key" => "snmp:#{target_ip}:7",
          "metric_class" => "snmp",
          "metric_name" => "ifHCInOctets",
          "if_index" => 7,
          "state" => "anomaly_open",
          "target_device_ip" => target_ip
        },
        "source_identity" => %{
          "agent_id" => "agent-ns03",
          "host_id" => "ns03",
          "target_device_ip" => target_ip
        }
      }

      row =
        AnalyticsSignals.parse_message(%{
          data: Jason.encode!(payload),
          metadata: %{
            subject: "signals.analytics.predictions.snmp:#{target_ip}:7",
            received_at: DateTime.utc_now()
          }
        })

      assert row.device["uid"] == target_device_uid
      assert row.metadata["service_radar"]["device_uid"] == target_device_uid
      assert row.metadata["service_radar"]["device_id"] == target_device_uid
      assert row.metadata["service_radar"]["metric_name"] == "ifHCInOctets"
      assert row.metadata["service_radar"]["if_index"] == 7
      assert row.metadata["finding_info"]["dimensions"]["device_uid"] == target_device_uid
      assert row.metadata["finding_info"]["dimensions"]["device_id"] == target_device_uid
      assert row.metadata["finding_info"]["dimensions"]["series_key"] == "snmp:#{target_ip}:7"
      assert row.metadata["finding_info"]["dimensions"]["metric_name"] == "ifHCInOctets"
      assert row.metadata["finding_info"]["dimensions"]["if_index"] == 7
    end

    test "withholds SNMP anomaly verdicts when the polled target is missing" do
      attach_withheld_anomaly_telemetry()

      payload = %{
        "event_id" => "snmp-target-missing",
        "signal_type" => "prediction",
        "event_type" => "anomaly",
        "class_uid" => 2004,
        "time" => 1_812_456_000_000,
        "severity_id" => 4,
        "device_uid" => "agent-dusk01",
        "agent_id" => "agent-dusk01",
        "anomaly" => %{
          "series_key" => "v2:class=snmp:identity=agent-dusk01:if_index=6",
          "metric_class" => "snmp",
          "state" => "anomaly_open"
        },
        "source_identity" => %{
          "agent_id" => "agent-dusk01",
          "host_id" => "dusk01"
        }
      }

      assert AnalyticsSignals.parse_message(%{
               data: Jason.encode!(payload),
               metadata: %{
                 subject: "signals.analytics.predictions.snmp.agent-dusk01.6",
                 received_at: DateTime.utc_now()
               }
             }) == nil

      assert_receive {:withheld_anomaly,
                      [:serviceradar, :event_writer, :anomaly_detection, :withheld], %{count: 1},
                      %{
                        reason: :snmp_target_missing,
                        metric_class: "snmp",
                        target_device_ip: nil
                      }}
    end

    test "withholds SNMP anomaly when only the target IP resolves but the metric tuple does not" do
      attach_withheld_anomaly_telemetry()
      target_ip = "10.0.0.25"

      seed_device_resolution(
        %{
          device_uid: target_ip,
          agent_id: nil,
          hostname: nil,
          ip: target_ip,
          partition: nil
        },
        "sr:target-without-interface-metric"
      )

      payload = %{
        "event_id" => "snmp-target-no-metric-tuple",
        "signal_type" => "prediction",
        "event_type" => "anomaly",
        "class_uid" => 2004,
        "time" => 1_812_456_000_000,
        "severity_id" => 4,
        "device_uid" => "agent-dusk01",
        "agent_id" => "agent-dusk01",
        "target_device_ip" => target_ip,
        "anomaly" => %{
          "series_key" => "snmp:#{target_ip}:7",
          "metric_class" => "snmp.interface",
          "metric_name" => "ifHCInOctets",
          "if_index" => 7,
          "state" => "anomaly_open",
          "target_device_ip" => target_ip
        }
      }

      assert AnalyticsSignals.parse_message(%{
               data: Jason.encode!(payload),
               metadata: %{
                 subject: "signals.analytics.predictions.snmp:#{target_ip}:7",
                 received_at: DateTime.utc_now()
               }
             }) == nil

      assert_receive {:withheld_anomaly,
                      [:serviceradar, :event_writer, :anomaly_detection, :withheld], %{count: 1},
                      %{
                        reason: :snmp_interface_metric_unresolvable,
                        metric_class: "snmp.interface",
                        metric_name: "ifHCInOctets",
                        if_index: 7,
                        target_device_ip: ^target_ip
                      }}
    end

    test "accepts canonical SNMP target device identity without target IP" do
      seed_snmp_metric_resolution(
        %{
          device_uid: "sr:farm01",
          metric_name: "ifHCInOctets",
          if_index: 6
        },
        "sr:farm01"
      )

      payload = %{
        "event_id" => "snmp-canonical-target",
        "signal_type" => "prediction",
        "event_type" => "anomaly",
        "class_uid" => 2004,
        "time" => 1_812_456_000_000,
        "severity_id" => 4,
        "device_uid" => "sr:farm01",
        "agent_id" => "agent-dusk01",
        "anomaly" => %{
          "series_key" => "v2:class=snmp.interface:identity=sr:farm01:if_index=6",
          "metric_class" => "snmp.interface",
          "metric_name" => "ifHCInOctets",
          "state" => "anomaly_open"
        },
        "source_identity" => %{
          "series_key" => "v2:class=snmp.interface:identity=sr:farm01:if_index=6",
          "metric_class" => "snmp.interface",
          "metric_name" => "ifHCInOctets",
          "device_id" => "sr:farm01",
          "agent_id" => "agent-dusk01",
          "tags" => %{"if_index" => "6"}
        }
      }

      row =
        AnalyticsSignals.parse_message(%{
          data: Jason.encode!(payload),
          metadata: %{
            subject: "signals.analytics.predictions.snmp.sr-farm01.6",
            received_at: DateTime.utc_now()
          }
        })

      assert row.device["uid"] == "sr:farm01"
      assert row.metadata["service_radar"]["device_uid"] == "sr:farm01"
      assert row.metadata["service_radar"]["device_id"] == "sr:farm01"
      assert row.metadata["service_radar"]["metric_name"] == "ifHCInOctets"
      assert row.metadata["service_radar"]["if_index"] == 6
      assert row.metadata["finding_info"]["dimensions"]["device_uid"] == "sr:farm01"
      assert row.metadata["finding_info"]["dimensions"]["device_id"] == "sr:farm01"
      assert row.metadata["finding_info"]["dimensions"]["metric_name"] == "ifHCInOctets"
      assert row.metadata["finding_info"]["dimensions"]["if_index"] == 6
    end

    test "SNMP anomaly metadata exposes the metric tuple even when metric series key differs" do
      target_ip = "10.0.0.30"
      target_device_uid = "sr:farm01"

      seed_snmp_metric_resolution(
        %{
          target_device_ip: target_ip,
          ip: target_ip,
          metric_name: "ifHCOutOctets",
          if_index: 4
        },
        target_device_uid
      )

      metric_tuple = %{
        "device_id" => target_device_uid,
        "metric_name" => "ifHCOutOctets",
        "if_index" => 4,
        "series_key" => "metric:#{target_device_uid}:ifHCOutOctets:4"
      }

      anomaly_series_key = "edge:v2:agent-dusk01:#{target_ip}:ifHCOutOctets:4"

      payload = %{
        "event_id" => "snmp-metric-tuple",
        "signal_type" => "prediction",
        "event_type" => "anomaly",
        "class_uid" => 2004,
        "time" => 1_812_456_000_000,
        "severity_id" => 5,
        "device_uid" => "agent-dusk01",
        "agent_id" => "agent-dusk01",
        "target_device_ip" => target_ip,
        "anomaly" => %{
          "series_key" => anomaly_series_key,
          "metric_class" => "snmp.interface",
          "metric_name" => metric_tuple["metric_name"],
          "if_index" => metric_tuple["if_index"],
          "state" => "anomaly_open",
          "target_device_ip" => target_ip
        }
      }

      row =
        AnalyticsSignals.parse_message(%{
          data: Jason.encode!(payload),
          metadata: %{
            subject: "signals.analytics.predictions.#{anomaly_series_key}",
            received_at: DateTime.utc_now()
          }
        })

      dimensions = row.metadata["finding_info"]["dimensions"]

      assert row.device["uid"] == metric_tuple["device_id"]
      assert dimensions["device_id"] == metric_tuple["device_id"]
      assert dimensions["metric_name"] == metric_tuple["metric_name"]
      assert dimensions["if_index"] == metric_tuple["if_index"]
      refute dimensions["series_key"] == metric_tuple["series_key"]
    end
  end
end
