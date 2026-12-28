defmodule ServiceRadar.EventWriter.Processors.AnalyticsSignalsAnomalyMetadataTest do
  use ServiceRadar.DataCase, async: false

  import ServiceRadar.TestSupport.AnalyticsSignalFixtures

  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals
  alias ServiceRadar.Observability.AnomalyDetection.SeriesKey

  describe "alert evaluation rows" do
    test "stores edge and central verdicts under the same canonical series key after device re-key" do
      raw_device = "raw-worker-join-key"
      agent_id = "agent-join-key"
      partition = "prod-east"
      canonical_device = "sr:join-key-device"

      seed_device_resolution(
        %{
          device_uid: raw_device,
          agent_id: agent_id,
          hostname: raw_device,
          ip: nil,
          partition: partition
        },
        canonical_device
      )

      source_identity = %{
        "series_key" => "edge-producer-provisional-key",
        "metric_class" => "sysmon.cpu",
        "metric_name" => "cpu.usage_percent",
        "partition" => partition,
        "agent_id" => agent_id,
        "host_id" => raw_device,
        "device_id" => raw_device,
        "tags" => %{"core_id" => "6"}
      }

      canonical_series_key =
        source_identity
        |> Map.put("device_id", canonical_device)
        |> SeriesKey.from_source_identity()

      refute canonical_series_key == source_identity["series_key"]

      edge = %{
        "event_id" => "anomaly-edge-join-key",
        "signal_type" => "prediction",
        "event_type" => "anomaly",
        "class_uid" => 2004,
        "timestamp" => "2026-06-12T12:00:00Z",
        "severity_id" => 4,
        "device_uid" => raw_device,
        "agent_id" => agent_id,
        "hostname" => raw_device,
        "partition" => partition,
        "verdict_source" => "edge-spike",
        "source_identity" => source_identity,
        "anomaly" => %{
          "series_key" => source_identity["series_key"],
          "metric_class" => "sysmon.cpu",
          "metric_name" => "cpu.usage_percent",
          "state" => "anomaly_open"
        }
      }

      central =
        edge
        |> Map.put("event_id", "anomaly-central-join-key")
        |> Map.put("device_uid", canonical_device)
        |> Map.put("verdict_source", "central-seasonal")
        |> Map.delete("source_identity")
        |> put_in(["anomaly", "series_key"], canonical_series_key)

      edge_row =
        AnalyticsSignals.parse_message(%{
          data: Jason.encode!(edge),
          metadata: %{
            subject: "signals.analytics.predictions.#{source_identity["series_key"]}",
            received_at: DateTime.utc_now()
          }
        })

      central_row =
        AnalyticsSignals.parse_message(%{
          data: Jason.encode!(central),
          metadata: %{
            subject: "signals.analytics.predictions.#{canonical_series_key}",
            received_at: DateTime.utc_now()
          }
        })

      assert edge_row.device["uid"] == canonical_device
      assert edge_row.metadata["service_radar"]["device_uid"] == canonical_device

      for row <- [edge_row, central_row] do
        assert row.metadata["service_radar"]["series_key"] == canonical_series_key
        assert row.metadata["security_signal"]["series_key"] == canonical_series_key
        assert row.metadata["detection_finding"]["series_key"] == canonical_series_key
        assert row.metadata["finding_info"]["dimensions"]["series_key"] == canonical_series_key
        assert row.metadata["finding_info"]["dimensions"]["device_uid"] == canonical_device
      end

      # Re-keying preserves series correlation without joining independent detector lifecycles.
      edge_uid = edge_row.metadata["service_radar"]["finding_uid"]
      seasonal_uid = central_row.metadata["service_radar"]["finding_uid"]
      assert is_binary(edge_uid) and is_binary(seasonal_uid)
      refute edge_uid == seasonal_uid
    end

    test "overwrites stale edge finding_info with canonical device and series identity" do
      edge = %{
        "event_id" => "anomaly-edge-stale-finding-info",
        "signal_type" => "prediction",
        "event_type" => "anomaly",
        "class_uid" => 2004,
        "time" => 1_812_456_000_000,
        "severity_id" => 4,
        "device_uid" => "sr:canonical-device",
        "verdict_source" => "edge-spike",
        "finding_info" => %{
          "uid" => "stale-producer-uid",
          "group_uid" => "stale-producer-group",
          "title" => "Producer supplied title",
          "dimensions" => %{
            "device_uid" => "raw-agent-device",
            "series_key" => "edge-hint-provisional",
            "metric_class" => "sysmon.cpu"
          }
        },
        "anomaly" => %{
          "series_key" => "canonical-series-key",
          "metric_class" => "sysmon.cpu",
          "state" => "anomaly_open"
        }
      }

      meta = %{
        subject: "signals.analytics.predictions.canonical-series-key",
        received_at: DateTime.utc_now()
      }

      stale_row = AnalyticsSignals.parse_message(%{data: Jason.encode!(edge), metadata: meta})

      canonical_row =
        AnalyticsSignals.parse_message(%{
          data: Jason.encode!(Map.delete(edge, "finding_info")),
          metadata: meta
        })

      finding_info = stale_row.metadata["finding_info"]

      assert finding_info["uid"] == canonical_row.metadata["finding_info"]["uid"]
      assert finding_info["group_uid"] == finding_info["uid"]
      refute finding_info["uid"] == "stale-producer-uid"
      refute finding_info["group_uid"] == "stale-producer-group"
      refute finding_info["title"] == "Producer supplied title"
      assert finding_info["title"] == "Anomaly detection: sysmon.cpu canonical-series-key"

      assert finding_info["dimensions"]["device_uid"] == "sr:canonical-device"
      assert finding_info["dimensions"]["series_key"] == "canonical-series-key"
      assert finding_info["dimensions"]["metric_class"] == "sysmon.cpu"

      assert stale_row.metadata["service_radar"]["finding_uid"] == finding_info["uid"]
      assert stale_row.metadata["service_radar"]["series_key"] == "canonical-series-key"
      assert stale_row.metadata["security_signal"]["finding_uid"] == finding_info["uid"]
    end

    test "preserves edge anomaly episode window and peak metadata" do
      payload = %{
        "event_id" => "anomaly-edge-episode-context",
        "signal_type" => "prediction",
        "event_type" => "anomaly",
        "class_uid" => 2004,
        "time" => 1_812_456_040_000,
        "severity_id" => 4,
        "device_uid" => "sr:host-a",
        "verdict_source" => "edge-spike",
        "anomaly" => %{
          "series_key" => "cpu-series-a",
          "metric_class" => "sysmon.cpu",
          "metric_name" => "cpu.usage_percent",
          "state" => "anomaly_open",
          "detector_state" => "anomalous",
          "score" => 6.2,
          "baseline_count" => 30,
          "consecutive_anomalous" => 8,
          "signals" => [
            %{
              "name" => "rolling_zscore",
              "enabled" => true,
              "ready" => true,
              "breached" => true,
              "score" => 6.2,
              "threshold" => 3.0,
              "sample_count" => 300,
              "mean" => 10.4,
              "stddev" => 12.5,
              "reason" => "rolling_zscore breach"
            }
          ],
          "sample_value" => 88.0,
          "observed_at_unix_nano" => 1_812_456_040_000_000_000,
          "episode_started_at_unix_nano" => 1_812_456_010_000_000_000,
          "episode_ended_at_unix_nano" => 1_812_456_040_000_000_000,
          "episode_peak_value" => 97.7,
          "episode_peak_at_unix_nano" => 1_812_456_022_000_000_000
        }
      }

      row =
        AnalyticsSignals.parse_message(%{
          data: Jason.encode!(payload),
          metadata: %{
            subject: "signals.analytics.predictions.cpu-series-a",
            received_at: DateTime.utc_now()
          }
        })

      dimensions = row.metadata["finding_info"]["dimensions"]

      assert row.metadata["service_radar"]["verdict_source"] == "edge-spike"
      assert row.metadata["detection_finding"]["score"] == 6.2
      assert row.metadata["detection_finding"]["consecutive_anomalous"] == 8
      assert [signal] = row.metadata["detection_finding"]["signals"]
      assert signal["name"] == "rolling_zscore"
      assert signal["threshold"] == 3.0
      assert signal["sample_count"] == 300
      assert dimensions["detector_state"] == "anomalous"
      assert dimensions["score"] == 6.2
      assert dimensions["baseline_count"] == 30
      assert dimensions["consecutive_anomalous"] == 8
      assert [dimension_signal] = dimensions["signals"]
      assert dimension_signal["name"] == "rolling_zscore"
      assert dimension_signal["mean"] == 10.4
      assert dimension_signal["stddev"] == 12.5
      assert dimensions["sample_value"] == 88.0
      assert dimensions["observed_at_unix_nano"] == 1_812_456_040_000_000_000
      assert dimensions["episode_started_at_unix_nano"] == 1_812_456_010_000_000_000
      assert dimensions["episode_ended_at_unix_nano"] == 1_812_456_040_000_000_000
      assert dimensions["episode_peak_value"] == 97.7
      assert dimensions["episode_peak_at_unix_nano"] == 1_812_456_022_000_000_000
    end

    test "uses structured anomaly dimensions for titles when series keys are opaque" do
      target_ip = "192.0.2.20"

      seed_snmp_metric_resolution(
        %{
          target_device_ip: target_ip,
          ip: target_ip,
          metric_name: "ifHCInOctets",
          if_index: 7
        },
        "sr:opaque-snmp-target"
      )

      opaque_series_key =
        "v2|partition=64656661756c74|identity=31302e302e302e3230|metric=69664843496e4f6374657473"

      payload = %{
        "event_id" => "anomaly-edge-opaque-series-key",
        "signal_type" => "prediction",
        "event_type" => "anomaly",
        "class_uid" => 2004,
        "timestamp" => "2026-06-12T12:00:00Z",
        "severity_id" => 4,
        "device_uid" => target_ip,
        "target_device_ip" => target_ip,
        "verdict_source" => "edge-spike",
        "anomaly" => %{
          "series_key" => opaque_series_key,
          "metric_class" => "snmp.interface",
          "metric_name" => "ifHCInOctets",
          "target_device_ip" => target_ip,
          "interface_name" => "uplink0",
          "if_index" => 7,
          "state" => "anomaly_open"
        }
      }

      row =
        AnalyticsSignals.parse_message(%{
          data: Jason.encode!(payload),
          metadata: %{
            subject: "signals.analytics.predictions.#{opaque_series_key}",
            received_at: DateTime.utc_now()
          }
        })

      finding_info = row.metadata["finding_info"]
      dimensions = finding_info["dimensions"]

      assert finding_info["title"] ==
               "Anomaly detection: ifHCInOctets 192.0.2.20 uplink0 ifIndex 7"

      refute finding_info["title"] =~ "v2|"
      assert dimensions["series_key"] == opaque_series_key
      assert dimensions["metric_name"] == "ifHCInOctets"
      assert dimensions["target_device_ip"] == target_ip
      assert dimensions["interface_name"] == "uplink0"
      assert dimensions["if_index"] == 7
      assert dimensions["resource_label"] == "192.0.2.20 uplink0 ifIndex 7"
    end

    test "withholds future versioned opaque SNMP series keys when target is unresolved" do
      opaque_series_key =
        "v3:partition=64656661756c74:class=736e6d702e696e74657266616365:identity=31302e302e302e3230"

      payload = %{
        "event_id" => "anomaly-edge-future-opaque-series-key",
        "signal_type" => "prediction",
        "event_type" => "anomaly",
        "class_uid" => 2004,
        "timestamp" => "2026-06-12T12:00:00Z",
        "severity_id" => 4,
        "device_uid" => "10.0.0.20",
        "verdict_source" => "edge-spike",
        "anomaly" => %{
          "series_key" => opaque_series_key,
          "metric_class" => "snmp.interface",
          "state" => "anomaly_open"
        }
      }

      row =
        AnalyticsSignals.parse_message(%{
          data: Jason.encode!(payload),
          metadata: %{
            subject: "signals.analytics.predictions.#{opaque_series_key}",
            received_at: DateTime.utc_now()
          }
        })

      assert row == nil
    end
  end
end
