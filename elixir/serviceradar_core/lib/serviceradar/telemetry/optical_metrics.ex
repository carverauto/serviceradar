defmodule ServiceRadar.Telemetry.OpticalMetrics do
  @moduledoc """
  Canonical NATS JetStream metric subject prefixes for optical transceiver DOM,
  hardware environmental sensors, and hardware/TCAM resource utilization.

  All collectors (gNMI and SNMP) MUST publish these samples onto JetStream so
  `telemetry-writer` persists them into the single active telemetry backend
  (StarRocks when enabled, CNPG otherwise).
  """

  @optical_subject_prefix "metrics.optical.dom"
  @sensor_subject_prefix "metrics.hardware.sensors"
  @resource_subject_prefix "metrics.hardware.resources"

  @doc "Returns the JetStream subject prefix for optical DOM telemetry."
  @spec optical_subject_prefix() :: String.t()
  def optical_subject_prefix, do: @optical_subject_prefix

  @doc "Returns the JetStream subject prefix for hardware sensor telemetry."
  @spec sensor_subject_prefix() :: String.t()
  def sensor_subject_prefix, do: @sensor_subject_prefix

  @doc "Returns the JetStream subject prefix for hardware resource telemetry."
  @spec resource_subject_prefix() :: String.t()
  def resource_subject_prefix, do: @resource_subject_prefix
end
