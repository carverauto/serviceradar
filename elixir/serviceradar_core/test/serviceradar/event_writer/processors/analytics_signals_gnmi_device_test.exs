defmodule ServiceRadar.EventWriter.Processors.AnalyticsSignalsGnmiDeviceTest do
  use ExUnit.Case, async: false

  alias ServiceRadar.EventWriter.DeviceCorrelation
  alias ServiceRadar.EventWriter.DeviceCorrelationCache
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals
  alias ServiceRadar.EventWriter.Processors.AnalyticsSignals.AnomalyDevice

  setup do
    if :ets.whereis(:serviceradar_device_correlation_cache) == :undefined do
      :ets.new(:serviceradar_device_correlation_cache, [
        :set,
        :public,
        :named_table,
        read_concurrency: true,
        write_concurrency: true
      ])
    end

    DeviceCorrelationCache.clear()
    on_exit(fn -> DeviceCorrelationCache.clear() end)
    :ok
  end

  test "resolves canonical device_uid directly for gNMI without routing through SNMP target IP" do
    DeviceCorrelationCache.put(
      DeviceCorrelationCache.cache_key(%{
        device_uid: "switch-core-01",
        partition: "default"
      }),
      "sr:switch-core-01"
    )

    payload = gnmi_payload(device_id: "switch-core-01", target_device_ip: "192.0.2.10")

    assert AnomalyDevice.anomaly_detection_device_uid(payload) == "sr:switch-core-01"
  end

  test "fails open to source_identity.device_id when gNMI device is not in cache" do
    DeviceCorrelationCache.put(
      DeviceCorrelationCache.cache_key(%{
        device_uid: "sr:switch-core-01",
        partition: "default"
      }),
      nil
    )

    payload = gnmi_payload(device_id: "sr:switch-core-01", series_key: "v2|opaque-key")

    assert AnomalyDevice.anomaly_detection_device_uid(payload) == "sr:switch-core-01"
  end

  test "correlates (device_uid, if_name) to inventory interface_uid and if_index for gNMI only" do
    cache_key =
      DeviceCorrelation.interface_by_name_cache_key("sr:switch-core-01", "Ethernet1/1")

    DeviceCorrelationCache.put_value(cache_key, %{
      interface_uid: "ifindex:101",
      if_index: 101
    })

    gnmi = gnmi_payload(device_id: "sr:switch-core-01", interface_name: "Ethernet1/1")

    assert AnomalyDevice.resolve_gnmi_interface("sr:switch-core-01", gnmi) == %{
             interface_uid: "ifindex:101",
             if_index: 101
           }

    snmp =
      gnmi
      |> put_in(["anomaly", "metric_class"], "snmp.interface")
      |> put_in(["source_identity", "metric_class"], "snmp.interface")

    assert AnomalyDevice.resolve_gnmi_interface("sr:switch-core-01", snmp) == nil

    gnmi_with_index = put_in(gnmi, ["source_identity", "if_index"], 101)
    assert AnomalyDevice.resolve_gnmi_interface("sr:switch-core-01", gnmi_with_index) == nil
  end

  test "parse_message enriches gNMI metadata with correlated interface while preserving wire if_index 0" do
    DeviceCorrelationCache.put(
      DeviceCorrelationCache.cache_key(%{
        device_uid: "sr:switch-core-01",
        partition: "default"
      }),
      "sr:switch-core-01"
    )

    DeviceCorrelationCache.put_value(
      DeviceCorrelation.interface_by_name_cache_key("sr:switch-core-01", "Ethernet1/1"),
      %{interface_uid: "ifindex:101", if_index: 101}
    )

    payload = gnmi_payload(device_id: "sr:switch-core-01", interface_name: "Ethernet1/1")

    row =
      AnalyticsSignals.parse_message(%{
        data: Jason.encode!(payload),
        metadata: %{
          subject: "signals.analytics.predictions.v1.b001.edge.switch-core-01",
          received_at: ~U[2026-12-30 09:00:00Z]
        }
      })

    assert row.device["uid"] == "sr:switch-core-01"
    assert row.metadata["service_radar"]["interface_uid"] == "ifindex:101"
    assert row.metadata["service_radar"]["interface_name"] == "Ethernet1/1"
    assert row.metadata["service_radar"]["if_index"] == 101
    assert row.metadata["service_radar"]["verdict_source"] == "jetstream-spike"
    assert row.metadata["detection_finding"]["interface_uid"] == "ifindex:101"
    assert row.metadata["finding_info"]["dimensions"]["interface_uid"] == "ifindex:101"
    assert row.metadata["finding_info"]["dimensions"]["interface_name"] == "Ethernet1/1"
    assert row.metadata["finding_info"]["dimensions"]["if_index"] == 101
    assert row.unmapped["source_identity"]["if_index"] == 0
    assert row.unmapped["source_identity"]["tags"]["interface"] == "Ethernet1/1"
  end

  test "parse_message falls back gracefully when gNMI interface_name has no inventory match" do
    DeviceCorrelationCache.put(
      DeviceCorrelationCache.cache_key(%{
        device_uid: "sr:switch-core-01",
        partition: "default"
      }),
      "sr:switch-core-01"
    )

    DeviceCorrelationCache.put(
      DeviceCorrelation.interface_by_name_cache_key("sr:switch-core-01", "Ethernet1/99"),
      nil
    )

    payload = gnmi_payload(device_id: "sr:switch-core-01", interface_name: "Ethernet1/99")

    row =
      AnalyticsSignals.parse_message(%{
        data: Jason.encode!(payload),
        metadata: %{
          subject: "signals.analytics.predictions.v1.b001.edge.switch-core-01",
          received_at: ~U[2026-12-30 09:00:00Z]
        }
      })

    assert row.device["uid"] == "sr:switch-core-01"
    refute Map.has_key?(row.metadata["service_radar"], "interface_uid")
    assert row.metadata["service_radar"]["interface_name"] == "Ethernet1/99"
    assert row.metadata["service_radar"]["if_index"] == nil
    assert row.unmapped["source_identity"]["if_index"] == 0
  end

  defp gnmi_payload(opts) do
    device_id = Keyword.fetch!(opts, :device_id)
    interface_name = Keyword.get(opts, :interface_name, "Ethernet1/1")
    target_device_ip = Keyword.get(opts, :target_device_ip)

    series_key =
      Keyword.get(
        opts,
        :series_key,
        "v2|partition=64656661756c74|identity=#{Base.encode16(device_id, case: :lower)}|metric=676e6d692e696e746572666163652e696e5f6f6374657473|tag_696e74657266616365=#{Base.encode16(interface_name, case: :lower)}"
      )

    %{
      "event_id" => "gnmi-device-test-#{System.unique_integer([:positive])}",
      "signal_type" => "prediction",
      "event_type" => "anomaly",
      "class_uid" => 2004,
      "timestamp" => "2026-12-30T09:00:00Z",
      "severity_id" => 4,
      "device_id" => device_id,
      "partition" => "default",
      "collector" => "anomaly_scorer",
      "verdict_source" => "jetstream-spike",
      "detector_method" => "rolling_robust_zscore",
      "target_device_ip" => target_device_ip,
      "source_identity" => %{
        "metric_class" => "gnmi",
        "metric_name" => "gnmi.interface.in_octets",
        "device_id" => device_id,
        "partition" => "default",
        "if_index" => 0,
        "interface_name" => interface_name,
        "tags" => %{"interface" => interface_name}
      },
      "anomaly" => %{
        "series_key" => series_key,
        "metric_class" => "gnmi",
        "metric_name" => "gnmi.interface.in_octets",
        "interface_name" => interface_name,
        "state" => "anomaly_open",
        "detector_state" => "anomalous",
        "consecutive_anomalous" => 5,
        "confirm_slots" => 5,
        "score" => 5.4
      }
    }
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Map.new()
  end
end
