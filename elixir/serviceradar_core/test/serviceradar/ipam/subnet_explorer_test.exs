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

  test "targeted CIDR exploration scopes SQL queries to the CIDR and queries discovered interfaces and routing evidence" do
    Process.put(:fake_subnet_repo_pid, self())

    assert {:ok, [track]} = SubnetExplorer.explore(%{cidr: "192.0.2.0/24"}, repo: FakeRepo)
    assert track.cidr == "192.0.2.0/24"

    assert_receive {:subnet_sql, iface_sql, ["192.0.2.0/24"]}
    assert iface_sql =~ "platform.discovered_interfaces"
    assert iface_sql =~ "<<= $1::text::cidr"

    assert_receive {:subnet_sql, arp_sql, ["192.0.2.0/24"]}
    assert arp_sql =~ "platform.device_arp_entries"
    assert arp_sql =~ "<<= $1::text::cidr"

    assert_receive {:subnet_sql, routing_sql, [["192.0.2.0/24"]]}
    assert routing_sql =~ "platform.routing_bgp_peers"
    assert routing_sql =~ "platform.routing_igp_adjacencies"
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

  test "fleet exploration normalizes CIDRs before pagination, scopes interface evidence to selected CIDRs, and overlays uncapped counts" do
    Process.put(:fake_subnet_repo_pid, self())

    Process.put(:fake_subnet_query_fn, fn sql, _params ->
      cond do
        sql =~ "WITH latest_revisions" ->
          {:ok, %{columns: ["cidr"], rows: [["192.0.2.0/24"]]}}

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
             rows: [["192.0.2.0/24", 12, 120, 108, 2, 127]]
           }}

        sql =~ "FROM platform.device_arp_entries a" ->
          {:ok,
           %{
             columns: ["device_uid", "ip_address", "mac_address", "if_name", "vlan_id"],
             rows: [["sr:gw-1", "192.0.2.55", "02:00:5e:00:01:55", "Vlan100", 100]]
           }}

        true ->
          {:ok, %{columns: [], rows: []}}
      end
    end)

    assert {:ok, [track]} =
             SubnetExplorer.explore(%{q: "192.0.2.55", limit: 10, offset: 0}, repo: FakeRepo)

    assert track.cidr == "192.0.2.0/24"
    assert track.interface_count == 12
    assert track.arp_count == 120
    assert track.arp_only_count == 108
    assert track.routing_count == 2
    assert track.observed_count == 127
    assert track.utilization_pct == 50.0

    assert_receive {:subnet_sql, cidr_sql, ["%192.0.2.55%", nil, 10, 0]}
    assert cidr_sql =~ "network(prefix::inet)"
    assert cidr_sql =~ "platform.device_arp_entries"

    assert_receive {:subnet_sql, iface_sql, [["192.0.2.0/24"]]}
    assert iface_sql =~ "platform.discovered_interfaces"
    assert iface_sql =~ "unnest($1::text[])"
  after
    Process.delete(:fake_subnet_query_fn)
    Process.delete(:fake_subnet_repo_pid)
  end

  test "rejects invalid CIDRs" do
    assert {:error, :invalid_cidr} = SubnetExplorer.calculate_cidr("not-a-cidr")
    assert {:error, :invalid_cidr} = SubnetExplorer.calculate_cidr("192.0.2.1/33")
  end
end
