defmodule ServiceRadar.NetworkDiscovery.WorldInventoryTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.NetworkDiscovery.WorldInventory

  @moduletag :db_free

  test "stored classification controls visibility independently of hostname" do
    cases = [
      {12, "workstation", 0},
      {10, "unknown", 1},
      {9, nil, 1},
      {11, nil, 1},
      {13, nil, 1},
      {14, nil, 1},
      {15, nil, 1},
      {0, "Router", 0},
      {nil, "Access Point", 1},
      {99, "wireless_controller", 1},
      {99, "load-balancer", 1},
      {99, "Hypervisor", 1},
      {99, "unknown", 2},
      {0, nil, 2},
      {2, "router", 2}
    ]

    for {type_id, type, expected} <- cases do
      assert %{id: "sr:device01", importance: ^expected} =
               WorldInventory.project(%{
                 uid: "sr:device01",
                 type_id: type_id,
                 type: type,
                 hostname: "router01.example.com"
               })
    end
  end

  test "falls back to stored device_role when type_id and type are unclassified" do
    for {device, expected} <- [
          {%{uid: "sr:sw1", type_id: 0, type: nil, device_role: "switch_l2"}, 1},
          {%{uid: "sr:sw2", type_id: nil, type: "", metadata: %{"device_role" => "switch_l2"}},
           1},
          {%{uid: "sr:ap1", type_id: 0, type: nil, device_role: "ap_bridge"}, 1},
          {%{uid: "sr:hv1", type_id: 99, type: "Other", device_role: "hypervisor"}, 1},
          {%{uid: "sr:rtr1", type_id: 0, type: nil, device_role: "router"}, 0},
          {%{uid: "sr:host1", type_id: 0, type: nil, device_role: "host"}, 2},
          # Explicit classified type_id still takes precedence over device_role
          {%{uid: "sr:ws1", type_id: 2, type: "Desktop", device_role: "switch_l2"}, 2}
        ] do
      assert %{importance: ^expected} = WorldInventory.project(device)
    end
  end

  test "unnamed devices show a usable address before falling back to the inventory ID" do
    id = "sr:fixture"
    device = %{uid: id, name: "  ", hostname: nil, ip: "192.0.2.81", mac: "021a.2b3c.4d5e"}

    assert %{id: ^id, label: "192.0.2.81"} = WorldInventory.project(device)

    assert %{label: "printer.example.org"} =
             WorldInventory.project(%{device | hostname: "printer.example.org"})

    assert %{label: "02:1A:2B:3C:4D:5E"} = WorldInventory.project(%{device | ip: nil})

    assert %{label: ^id} =
             WorldInventory.project(%{device | ip: "invalid", mac: "00:00:00:00:00:00"})
  end

  test "IP-shaped names cannot hide a better current address or a real host name" do
    device = %{uid: "sr:example", name: nil, hostname: nil, ip: "192.0.2.96"}

    for address <- ["fe80::d%eth1", "febf::45", "fdaf:1::3", "fc00::8", "192.0.2.50"] do
      assert %{label: "192.0.2.96"} = WorldInventory.project(%{device | name: address})
      assert %{label: "192.0.2.96"} = WorldInventory.project(%{device | hostname: address})

      assert %{label: "sensor.example.test"} =
               WorldInventory.project(%{device | name: address, hostname: "sensor.example.test"})

      assert %{label: ^address} = WorldInventory.project(%{device | name: address, ip: nil})
    end

    assert %{label: "2001:db8::91"} =
             WorldInventory.project(%{device | name: "fdab::9", ip: "2001:db8::91"})

    assert %{label: "fdab::9"} =
             WorldInventory.project(%{device | name: "fe80::b", ip: "fdab::9"})

    assert %{label: "sr:example"} =
             WorldInventory.project(%{device | name: "::1", hostname: "0.0.0.0", ip: nil})
  end

  test "display labels stay valid bounded UTF-8 without truncating identity" do
    id = "sr:" <> String.duplicate("x", 270)

    assert %{id: ^id, label: label} =
             WorldInventory.project(%{
               uid: id,
               name: String.duplicate("é", 127) <> "界",
               hostname: "host01.example.com"
             })

    assert label == String.duplicate("é", 127)
    assert String.valid?(label)
    assert byte_size(label) == 254

    assert %{label: "host02.example.com"} =
             WorldInventory.project(%{
               uid: "sr:device02",
               name: "  ",
               hostname: "host02.example.com"
             })

    assert %{label: "router03.example.com"} =
             WorldInventory.project(%{
               uid: "sr:device03",
               name: "2001:db8::1",
               hostname: "router03.example.com"
             })

    assert %{label: "192.0.2.10"} =
             WorldInventory.project(%{
               uid: "sr:device04",
               name: "192.0.2.10",
               hostname: nil
             })

    assert %{id: ^id, label: fallback} = WorldInventory.project(%{uid: id})
    assert fallback == "sr:" <> String.duplicate("x", 253)
  end
end
