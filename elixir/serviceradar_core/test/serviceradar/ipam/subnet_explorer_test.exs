defmodule ServiceRadar.IPAM.SubnetExplorerTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.IPAM.SubnetExplorer

  defmodule FakeRepo do
    def query(sql, params) do
      if pid = Process.get(:fake_subnet_repo_pid) do
        send(pid, {:subnet_sql, sql, params})
      end

      case Process.get(:fake_subnet_query_fn) do
        fun when is_function(fun, 2) -> fun.(sql, params)
        _ -> {:ok, %{columns: [], rows: []}}
      end
    end
  end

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

  test "excludes network address, matches canonicalized MACs, and correlates interfaces, ARP-only hosts, and routing peers" do
    interfaces = [
      # Network address .0 must NOT be counted as an allocated host IP on a /24
      %{device_uid: "sr:gw-1", if_name: "Vlan100", ip_address: "192.0.2.0"},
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
        mac_address: "02005E000110",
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
        mac_address: "02-00-5E-00-01-10",
        if_name: "Ethernet1/10"
      }
    ]

    routing_rows = [
      %{protocol: "bgp", device_uid: "sr:gw-1", peer_ip: "192.0.2.254", state: "established"}
    ]

    {:ok, track} =
      SubnetExplorer.classify_subnet("192.0.2.0/24", interfaces, arp_rows, fdb_rows, routing_rows)

    assert track.interface_count == 1
    assert track.arp_count == 3
    assert track.arp_only_count == 2
    assert track.routing_count == 1
    assert track.observed_count == 4

    assert Enum.map(track.arp_only_hosts, & &1.ip_address) == [
             "192.0.2.10",
             "192.0.2.11"
           ]

    host10 = Enum.find(track.arp_only_hosts, &(&1.ip_address == "192.0.2.10"))
    assert host10.mac_address == "02:00:5e:00:01:10"
    assert host10.switchports == [%{device_uid: "sr:sw-1", if_name: "Ethernet1/10", vlan_id: 100}]
  end

  test "targeted CIDR exploration defaults to redacting routing peer details unless explicitly authorized" do
    Process.put(:fake_subnet_repo_pid, self())

    Process.put(:fake_subnet_query_fn, fn sql, _params ->
      cond do
        sql =~ "WITH target_cidrs" ->
          {:ok,
           %{
             columns: [
               "cidr",
               "interface_count",
               "arp_count",
               "arp_only_count",
               "routing_count",
               "observed_count"
             ],
             rows: [["192.0.2.0/24", 1, 1, 0, 2, 2]]
           }}

        sql =~ "FROM platform.routing_bgp_peers" ->
          {:ok,
           %{
             columns: ["protocol", "device_uid", "vrf", "peer_ip", "state"],
             rows: [["bgp", "sr:gw-1", "default", "192.0.2.254", "established"]]
           }}

        true ->
          {:ok, %{columns: [], rows: []}}
      end
    end)

    assert {:ok, [redacted]} = SubnetExplorer.explore(%{cidr: "192.0.2.0/24"}, repo: FakeRepo)
    assert redacted.cidr == "192.0.2.0/24"
    assert redacted.routing_entries == []
    assert redacted.routing_count == 2
    assert redacted.observed_count == 2

    assert {:ok, [authorized]} =
             SubnetExplorer.explore(%{cidr: "192.0.2.0/24"},
               repo: FakeRepo,
               include_routing_details: true
             )

    assert length(authorized.routing_entries) == 1
    assert hd(authorized.routing_entries)["peer_ip"] == "192.0.2.254"
  after
    Process.delete(:fake_subnet_query_fn)
    Process.delete(:fake_subnet_repo_pid)
  end

  test "excludes IPv4 network and broadcast addresses across interfaces, ARP, and routing while preserving /31, /32, and IPv6" do
    {:ok, slash30} =
      SubnetExplorer.classify_subnet(
        "192.0.2.0/30",
        [
          %{device_uid: "sr:gw-1", if_name: "Eth1", ip_address: "192.0.2.0"},
          %{device_uid: "sr:gw-1", if_name: "Eth1", ip_address: "192.0.2.1"},
          %{device_uid: "sr:gw-1", if_name: "Eth1", ip_address: "192.0.2.3"}
        ],
        [
          %{device_uid: "sr:gw-1", ip_address: "192.0.2.0", mac_address: "02:00:5e:00:00:00"},
          %{device_uid: "sr:gw-1", ip_address: "192.0.2.3", mac_address: "ff:ff:ff:ff:ff:ff"}
        ],
        [],
        [
          %{protocol: "bgp", device_uid: "sr:gw-1", peer_ip: "192.0.2.3", state: "established"}
        ]
      )

    assert slash30.usable_hosts == 2
    assert slash30.interface_count == 1
    assert slash30.arp_count == 0
    assert slash30.routing_count == 0
    assert slash30.observed_count == 1
    assert slash30.utilization_pct == 50.0

    {:ok, slash31} =
      SubnetExplorer.classify_subnet(
        "192.0.2.0/31",
        [%{device_uid: "sr:gw-1", if_name: "Eth1", ip_address: "192.0.2.0"}],
        [%{device_uid: "sr:gw-1", ip_address: "192.0.2.1", mac_address: "02:00:5e:00:00:01"}],
        [],
        []
      )

    assert slash31.usable_hosts == 2
    assert slash31.observed_count == 2
    assert slash31.utilization_pct == 100.0

    {:ok, slash32} =
      SubnetExplorer.classify_subnet(
        "192.0.2.9/32",
        [%{device_uid: "sr:gw-1", if_name: "Lo0", ip_address: "192.0.2.9"}],
        [],
        [],
        []
      )

    assert slash32.usable_hosts == 1
    assert slash32.observed_count == 1
    assert slash32.utilization_pct == 100.0
  end

  test "fleet exploration normalizes overlapping host prefixes and deduplicates shared addresses across interfaces, ARP, and routing" do
    Process.put(:fake_subnet_query_fn, fn sql, _params ->
      cond do
        sql =~ "WITH latest_revisions" ->
          {:ok,
           %{columns: ["cidr"], rows: [["192.0.2.10/24"], ["192.0.2.20/24"], ["198.51.100.5/30"]]}}

        sql =~ "FROM latest_interfaces" and sql =~ "AS ip_address" ->
          {:ok,
           %{
             columns: ["device_uid", "if_name", "ip_address"],
             rows: [
               ["sr:gw-1", "Vlan100", "192.0.2.0"],
               ["sr:gw-1", "Vlan100", "192.0.2.1"],
               ["sr:gw-2", "Eth1/1", "198.51.100.5"]
             ]
           }}

        sql =~ "FROM platform.device_arp_entries a" ->
          {:ok,
           %{
             columns: ["device_uid", "ip_address", "mac_address", "if_name", "vlan_id"],
             rows: [
               ["sr:gw-1", "192.0.2.1", "02:00:5e:00:01:01", "Vlan100", 100],
               ["sr:gw-1", "192.0.2.55", "02:00:5e:00:01:55", "Vlan100", 100],
               ["sr:gw-1", "192.0.2.255", "ff:ff:ff:ff:ff:ff", "Vlan100", 100]
             ]
           }}

        sql =~ "FROM platform.routing_bgp_peers" ->
          {:ok,
           %{
             columns: ["protocol", "device_uid", "vrf", "peer_ip", "state"],
             rows: [
               ["bgp", "sr:gw-1", "default", "192.0.2.1", "established"],
               ["bgp", "sr:gw-1", "default", "192.0.2.2", "established"],
               ["ospf", "sr:gw-2", "0.0.0.0", "198.51.100.6", "full"]
             ]
           }}

        true ->
          {:ok, %{columns: [], rows: []}}
      end
    end)

    assert {:ok, [net_a, net_b]} =
             SubnetExplorer.explore(%{limit: 10, offset: 0},
               repo: FakeRepo,
               include_routing_details: true
             )

    assert net_a.cidr == "192.0.2.0/24"
    assert net_a.interface_count == 1
    assert net_a.arp_count == 2
    assert net_a.arp_only_count == 1
    assert net_a.routing_count == 2
    assert net_a.observed_count == 3
    assert net_a.utilization_pct == Float.round(3 / 254 * 100.0, 2)

    assert net_b.cidr == "198.51.100.4/30"
    assert net_b.usable_hosts == 2
    assert net_b.interface_count == 1
    assert net_b.routing_count == 1
    assert net_b.observed_count == 2
    assert net_b.utilization_pct == 100.0
  after
    Process.delete(:fake_subnet_query_fn)
  end

  test "rejects invalid CIDRs" do
    assert {:error, :invalid_cidr} = SubnetExplorer.calculate_cidr("not-a-cidr")
    assert {:error, :invalid_cidr} = SubnetExplorer.calculate_cidr("192.0.2.1/33")
  end

  test "classify_subnet canonicalizes equivalent IPv6 spellings across interfaces, NDP, and routing" do
    {:ok, track} =
      SubnetExplorer.classify_subnet(
        "2001:db8::/64",
        [
          %{device_uid: "sr:gw-1", if_name: "Eth1/1", ip_address: "2001:db8::1"},
          %{device_uid: "sr:gw-1", if_name: "Eth1/1", ip_address: "2001:0db8:0:0:0:0:0:1"}
        ],
        [
          %{
            device_uid: "sr:gw-1",
            ip_address: "2001:0DB8:0000:0000:0000:0000:0000:0001",
            mac_address: "02:00:5e:00:06:01",
            if_name: "Eth1/1",
            vlan_id: 100
          },
          %{
            device_uid: "sr:gw-1",
            ip_address: "2001:0db8::0002",
            mac_address: "02:00:5e:00:06:02",
            if_name: "Eth1/1",
            vlan_id: 100
          }
        ],
        [],
        [
          %{
            protocol: "bgp",
            device_uid: "sr:gw-1",
            peer_ip: "2001:0db8:0:0:0:0:0:1",
            state: "established"
          }
        ]
      )

    assert track.interface_count == 1
    assert track.arp_only_count == 1
    assert Enum.map(track.arp_only_hosts, & &1.ip_address) == ["2001:db8::2"]
    assert track.observed_count == 2
  end
end
