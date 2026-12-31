defmodule ServiceRadar.Telemetry.OpticalMetrics do
  @moduledoc """
  Canonical NATS JetStream metric subjects and metric names for optical
  transceiver DOM, hardware environmental sensors, and hardware/TCAM resource
  utilization.

  All collectors (gNMI and SNMP) MUST publish these samples onto JetStream so
  `telemetry-writer` persists them into the single active telemetry backend
  (StarRocks when enabled, CNPG otherwise).
  """

  @optical_subject_prefix "metrics.optical.dom"
  @sensor_subject_prefix "metrics.hardware.sensors"
  @resource_subject_prefix "metrics.hardware.resources"

  @optical_metrics %{
    rx_power_dbm: %{
      name: "transceiver.rx_power_dbm",
      gnmi_name: "gnmi.transceiver.rx_power",
      unit: "dBm"
    },
    tx_power_dbm: %{
      name: "transceiver.tx_power_dbm",
      gnmi_name: "gnmi.transceiver.tx_power",
      unit: "dBm"
    },
    bias_ma: %{
      name: "transceiver.bias_ma",
      gnmi_name: "gnmi.transceiver.bias_current",
      unit: "mA"
    },
    temp_c: %{name: "transceiver.temp_c", gnmi_name: "gnmi.transceiver.temperature", unit: "Cel"},
    voltage_v: %{name: "transceiver.voltage_v", gnmi_name: "gnmi.transceiver.voltage", unit: "V"},
    pre_fec_ber: %{
      name: "transceiver.pre_fec_ber",
      gnmi_name: "gnmi.transceiver.pre_fec_ber",
      unit: "1"
    },
    post_fec_uncorrectable: %{
      name: "transceiver.post_fec_uncorrectable",
      gnmi_name: "gnmi.transceiver.post_fec_uncorrectable",
      unit: "1"
    }
  }

  @sensor_metrics %{
    value: %{name: "hardware.sensor.value", unit: "1"},
    temperature: %{name: "hardware.sensor.temperature", unit: "Cel"},
    fan_rpm: %{name: "hardware.sensor.fan_rpm", unit: "rpm"},
    voltage: %{name: "hardware.sensor.voltage", unit: "V"},
    current: %{name: "hardware.sensor.current", unit: "A"},
    power: %{name: "hardware.sensor.power", unit: "W"}
  }

  @resource_metrics %{
    used: %{name: "hardware.resource.used", unit: "1"},
    limit: %{name: "hardware.resource.limit", unit: "1"},
    utilization_pct: %{name: "hardware.resource.utilization_pct", unit: "%"}
  }

  @doc "Returns the JetStream subject prefix for optical DOM telemetry."
  @spec optical_subject_prefix() :: String.t()
  def optical_subject_prefix, do: @optical_subject_prefix

  @doc "Returns the JetStream subject prefix for hardware sensor telemetry."
  @spec sensor_subject_prefix() :: String.t()
  def sensor_subject_prefix, do: @sensor_subject_prefix

  @doc "Returns the JetStream subject prefix for hardware resource telemetry."
  @spec resource_subject_prefix() :: String.t()
  def resource_subject_prefix, do: @resource_subject_prefix

  @doc "Returns canonical optical DOM metric definitions."
  @spec optical_metrics() :: map()
  def optical_metrics, do: @optical_metrics

  @doc "Returns canonical hardware sensor metric definitions."
  @spec sensor_metrics() :: map()
  def sensor_metrics, do: @sensor_metrics

  @doc "Returns canonical hardware resource metric definitions."
  @spec resource_metrics() :: map()
  def resource_metrics, do: @resource_metrics
end
