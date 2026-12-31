defmodule ServiceRadar.IPAM.SubnetExplorerTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.IPAM.SubnetExplorer

  test "calculates IPv4 and IPv6 CIDR boundaries accurately" do
    {:ok, v4} = SubnetExplorer.calculate_cidr("192.0.2.42/24")
    assert v4.cidr == "192.0.2.0/24"
    assert v4.family == 4
    assert v4.network_address == "192.0.2.0"
    assert v4.broadcast_address == "192.0.2.255"
    assert v4.first_host == "192.0.2.1"
    assert v4.last_host == "192.0.2.254"
    assert v4.usable_hosts == 254
    assert v4.netmask == "255.255.255.0"

    {:ok, v6} = SubnetExplorer.calculate_cidr("2001:db8:abcd::5/48")
    assert v6.cidr == "2001:db8:abcd::/48"
    assert v6.family == 6
    assert v6.network_address == "2001:db8:abcd::"
  end

  test "identifies ARP-only hosts and correlates FDB switchports within an observed /24" do
    interfaces = [
      %{device_uid: "sr:gw-1", if_name: "Vlan100", ip_address: "192.0.2.1"}
    ]

    arp_rows = [
      %{
        device_uid: "sr:gw-1",
        ip_address: "192.0.2.1",
        mac_address: "02:00:5e:00:01:01",
        if_name: "Vlan100",
        vlan_id: 100
      },
      %{
        device_uid: "sr:gw-1",
        ip_address: "192.0.2.10",
        mac_address: "02:00:5e:00:01:10",
        if_name: "Vlan100",
        vlan_id: 100
      },
      %{
        device_uid: "sr:gw-1",
        ip_address: "192.0.2.11",
        mac_address: "02:00:5e:00:01:11",
        if_name: "Vlan100",
        vlan_id: 100
      },
      %{
        device_uid: "sr:gw-1",
        ip_address: "192.0.2.12",
        mac_address: "02:00:5e:00:01:12",
        if_name: "Vlan100",
        vlan_id: 100
      },
      %{
        device_uid: "sr:gw-1",
        ip_address: "198.51.100.9",
        mac_address: "02:00:5e:00:02:09",
        if_name: "Vlan200",
        vlan_id: 200
      }
    ]

    fdb_rows = [
      %{
        device_uid: "sr:sw-1",
        vlan_id: 100,
        mac_address: "02:00:5e:00:01:10",
        if_name: "Ethernet1/10"
      }
    ]

    {:ok, track} = SubnetExplorer.classify_subnet("192.0.2.0/24", interfaces, arp_rows, fdb_rows)

    assert track.interface_count == 1
    assert track.arp_count == 4
    assert track.arp_only_count == 3
    assert track.observed_count == 4

    assert Enum.map(track.arp_only_hosts, & &1.ip_address) == [
             "192.0.2.10",
             "192.0.2.11",
             "192.0.2.12"
           ]

    host10 = Enum.find(track.arp_only_hosts, &(&1.ip_address == "192.0.2.10"))
    assert host10.switchports == [%{device_uid: "sr:sw-1", if_name: "Ethernet1/10", vlan_id: 100}]
  end

  test "rejects invalid CIDRs" do
    assert {:error, :invalid_cidr} = SubnetExplorer.calculate_cidr("not-a-cidr")
    assert {:error, :invalid_cidr} = SubnetExplorer.calculate_cidr("192.0.2.1/33")
  end
end
