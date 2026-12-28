defmodule ServiceRadar.TestSupport.AnalyticsSignalFixtures do
  @moduledoc false
  import ExUnit.Assertions, only: [assert: 1]

  alias ServiceRadar.EventWriter.DeviceCorrelation
  alias ServiceRadar.EventWriter.DeviceCorrelationCache

  def seed_device_resolution(candidate, uid) do
    DeviceCorrelationCache.put(DeviceCorrelationCache.cache_key(candidate), uid)
  end

  def seed_snmp_metric_resolution(candidate, uid) do
    key = DeviceCorrelation.snmp_interface_metric_cache_key(candidate)
    assert key
    DeviceCorrelationCache.put(key, uid)
  end
end
