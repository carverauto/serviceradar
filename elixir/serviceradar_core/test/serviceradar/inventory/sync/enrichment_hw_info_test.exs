defmodule ServiceRadar.Inventory.Sync.EnrichmentHwInfoTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Inventory.Sync.Enrichment

  test "reads nested hw_info and firmware/os aliases from plugin metadata" do
    hw_info =
      Enrichment.infer_hw_info(%{
        "serial_number" => "VN4BM3P0W5",
        "firmware_version" => "FL.10.13.1161",
        "hw_info" => %{
          "processor" => "PowerPC405",
          "memory_bytes" => 7_973_057_331,
          "total_ports" => 120,
          "free_ports" => 11,
          "driver_name" => "ArubaOS-CX",
          "chassis_serials" => ["VN4BM3P0W5", "VN4BM3P0X3"]
        }
      })

    assert hw_info["serial_number"] == "VN4BM3P0W5"
    assert hw_info["processor"] == "PowerPC405"
    assert hw_info["memory_bytes"] == 7_973_057_331
    assert hw_info["total_ports"] == 120
    assert hw_info["driver_name"] == "ArubaOS-CX"
    assert hw_info["firmware_version"] == "FL.10.13.1161"
    assert hw_info["chassis_serials"] == ["VN4BM3P0W5", "VN4BM3P0X3"]
  end

  test "infers Nokia vendor and Switch type for SR Linux SNMP metadata" do
    update = %{
      metadata: %{
        "sys_descr" => "SRLinux-v25.3.1 7220 IXR-D2L Copyright (c) Nokia.",
        "sys_object_id" => ".1.3.6.1.4.1.6527.1.20.26"
      }
    }

    assert %{vendor: "Nokia", vendor_class: :hardware} =
             Enrichment.infer_vendor_and_model(update, %{})

    assert {"Switch", 10, :snmp} = Enrichment.infer_device_type(update, %{})
  end

  test "infers Arista and Nokia vendors from enterprise sysObjectID prefixes" do
    assert %{vendor: "Arista", vendor_class: :hardware} =
             Enrichment.infer_vendor_and_model(
               %{metadata: %{"sys_object_id" => ".1.3.6.1.4.1.30065.1.2600"}},
               %{}
             )

    assert %{vendor: "Nokia", vendor_class: :hardware} =
             Enrichment.infer_vendor_and_model(
               %{metadata: %{"sys_object_id" => "1.3.6.1.4.1.6527.1.20.26"}},
               %{}
             )

    assert {"Switch", 10, :snmp} =
             Enrichment.infer_device_type(
               %{metadata: %{"sys_object_id" => ".1.3.6.1.4.1.6527.1.20.26"}},
               %{}
             )
  end
end
