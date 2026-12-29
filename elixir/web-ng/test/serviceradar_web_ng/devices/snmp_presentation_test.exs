defmodule ServiceRadarWebNG.Devices.SNMPPresentationTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Devices.SNMPPresentation
  alias ServiceRadarWebNG.Devices.SNMPReadings

  @moduletag :db_free

  @time ~U[2026-01-01 12:00:00Z]
  @profile %{id: "example", name: "Storage", enabled: true, poll_interval: 60}
  @storage "1.3.6.1.2.1.25.2.3.1"
  @used %{
    device_uid: "sr:example",
    snmp_profile_id: @profile.id,
    oid_index: "4.7",
    oid_name: "usage",
    oid: @storage <> ".6.4.7",
    data_type: "gauge",
    value: "12345",
    collected_at: @time
  }
  @allocation %{@used | oid: "." <> @storage <> ".4.4.7", value: "4096"}

  test "device and metrics grants are both required before any query" do
    for permissions <- [[], ["devices.view"], ["observability.metrics.view"]] do
      scope = %Scope{permissions: MapSet.new(permissions)}
      assert {:error, :forbidden} = SNMPReadings.fetch(scope, @used.device_uid, %{})
    end

    assert {:error, :forbidden} = SNMPReadings.authorize(nil)
    scope = %Scope{permissions: MapSet.new(["devices.view", "observability.metrics.view"])}
    assert :ok = SNMPReadings.authorize(scope)
  end

  test "capacity requires a matching allocation unit and keeps the raw counts and exact instance" do
    assert %{
             capacity_bytes: "50565120",
             base_oid: @storage <> ".6",
             oid: @storage <> ".6.4.7",
             value: "12345",
             unit: "allocation units",
             group: "Volume Capacity"
           } = reading(@used, [@allocation])

    assert %{capacity_bytes: "0"} = reading(%{@used | value: "0"}, [@allocation])

    for mismatch <- [
          %{oid_index: "4.70"},
          %{device_uid: "sr:other"},
          %{snmp_profile_id: "other"},
          %{collected_at: DateTime.shift(@time, second: -32)},
          %{value: "0"},
          %{data_type: "string"}
        ] do
      assert %{capacity_bytes: nil} = reading(@used, [Map.merge(@allocation, mismatch)])
    end
  end

  test "unknown profiles and malformed index evidence cannot imply freshness or a table" do
    assert %{base_oid: nil, group: "Other", table_oid: nil, capacity_bytes: nil} =
             reading(%{@used | oid_index: "14.7"}, [@allocation])

    assert %{freshness: :unknown, capacity_bytes: nil} = reading(@used, [@allocation], [])

    assert %{freshness: :disabled, capacity_bytes: nil} =
             reading(@used, [@allocation], [%{@profile | enabled: false}])

    assert %{freshness: :stale, age_seconds: 121} =
             reading(%{@used | collected_at: DateTime.shift(@time, second: -121)}, [])
  end

  test "explicitly textual sensors preserve numeric-looking strings without a state or unit" do
    sensor = %{@used | data_type: "string", oid: "1.3.6.1.4.1.6574.1.1.0", oid_index: "", value: "2"}
    assert %{value: "2", state: nil} = reading(sensor, [])
    assert %{value: "2", state: "Failed"} = reading(%{sensor | data_type: "gauge"}, [])
    assert %{value: "2", unit: nil} = reading(%{sensor | oid: "1.3.6.1.4.1.6574.1.2.0"}, [])
  end

  defp reading(fact, companions, profiles \\ [@profile]) do
    [result] = SNMPPresentation.readings([fact], profiles, companions, @time)
    result
  end
end
