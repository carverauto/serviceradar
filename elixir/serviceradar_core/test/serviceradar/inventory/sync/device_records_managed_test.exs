defmodule ServiceRadar.Inventory.Sync.DeviceRecordsManagedTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Inventory.Sync.DeviceRecords
  alias ServiceRadar.Inventory.Sync.Normalize

  test "honours explicit is_managed from a plugin inventory update" do
    timestamp = ~U[2026-08-29 17:00:00Z]

    unmanaged =
      Normalize.normalize_update(%{
        "ip" => "10.0.0.2",
        "hostname" => "inactive-sw",
        "source" => "opentext-nom",
        "is_managed" => false,
        "os" => %{"name" => "ArubaOS-CX", "version" => "FL.10.13.1161"},
        "hw_info" => %{"serial_number" => "ABC123", "memory_bytes" => 1024},
        "metadata" => %{"vendor_name" => "Aruba", "model" => "6300M", "device_type" => "Switch"}
      })

    [record] = DeviceRecords.build_device_upsert_records([{unmanaged, "dev-1"}], timestamp)
    assert record.is_managed == false
    assert record.os["name"] == "ArubaOS-CX"
    assert record.os["version"] == "FL.10.13.1161"
    assert record.hw_info["serial_number"] == "ABC123"
    assert record.hw_info["memory_bytes"] == 1024
    assert record.vendor_name == "Aruba"
  end

  test "keeps the previous default when a source does not speak to is_managed" do
    timestamp = ~U[2026-08-29 17:00:00Z]

    update =
      Normalize.normalize_update(%{
        "ip" => "10.0.0.3",
        "hostname" => "sweep-host",
        "source" => "sweep"
      })

    [record] = DeviceRecords.build_device_upsert_records([{update, "dev-2"}], timestamp)
    assert record.is_managed == true
  end

  test "derives uptime_seconds and last_reboot_at from metadata uptime when explicit uptime_seconds is absent" do
    timestamp = ~U[2026-12-31 12:00:00Z]

    from_timeticks =
      Normalize.normalize_update(%{
        "ip" => "192.0.2.10",
        "source" => "mapper",
        "last_seen_time" => "2026-12-31T12:00:00Z",
        "metadata" => %{"uptime" => "15701732"}
      })

    [timeticks_record] =
      DeviceRecords.build_device_upsert_records([{from_timeticks, "dev-3"}], timestamp)

    assert timeticks_record.uptime_seconds == 157_017
    assert timeticks_record.last_reboot_at == DateTime.shift(timestamp, second: -157_017)

    explicit_wins =
      Normalize.normalize_update(%{
        "ip" => "192.0.2.11",
        "source" => "mapper",
        "uptime_seconds" => 3600,
        "last_seen_time" => "2026-12-31T12:00:00Z",
        "metadata" => %{"uptime" => "15701732"}
      })

    [explicit_record] =
      DeviceRecords.build_device_upsert_records([{explicit_wins, "dev-4"}], timestamp)

    assert explicit_record.uptime_seconds == 3600
    assert explicit_record.last_reboot_at == ~U[2026-12-31 11:00:00Z]

    invalid_explicit =
      Normalize.normalize_update(%{
        "ip" => "192.0.2.12",
        "source" => "mapper",
        "uptime_seconds" => "-5",
        "metadata" => %{"uptime" => "15701732"}
      })

    assert invalid_explicit.uptime_seconds == nil
  end
end
