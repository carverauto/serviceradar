defmodule ServiceRadar.IPAM.SubnetExplorerDbTest do
  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.IPAM.SubnetExplorer
  alias ServiceRadar.Repo

  @moduletag :integration

  test "fleet exploration normalizes and deduplicates prefixes before pagination, uses latest interface revisions, and deduplicates observed hosts" do
    now = DateTime.utc_now()
    older = DateTime.shift(now, hour: -1)
    dev_a = "sr:subnet-db-a-#{System.unique_integer([:positive])}"
    dev_b = "sr:subnet-db-b-#{System.unique_integer([:positive])}"

    insert_device!(dev_a, "192.0.2.10", now)
    insert_device!(dev_b, "198.51.100.5", now)

    rev_a_old = insert_config_revision!(dev_a, older)
    rev_a = insert_config_revision!(dev_a, now)
    rev_b = insert_config_revision!(dev_b, now)

    insert_interface_fact!(rev_a_old, dev_a, "Vlan999", "203.0.113.1/24")
    insert_interface_fact!(rev_a, dev_a, "Vlan100", "192.0.2.10/24")
    insert_interface_fact!(rev_b, dev_b, "Vlan100", "192.0.2.20/24")
    insert_interface_fact!(rev_b, dev_b, "Eth1/1", "198.51.100.5/30")

    insert_discovered_interface!(dev_a, "if:vlan100", "Vlan100", ["192.0.2.10"], older)
    insert_discovered_interface!(dev_a, "if:vlan100", "Vlan100", ["192.0.2.11", "192.0.2.0"], now)
    insert_discovered_interface!(dev_b, "if:eth1", "Eth1/1", ["198.51.100.5"], now)

    insert_arp!(dev_a, "192.0.2.10", "02:00:5e:00:01:10", "Vlan100", 100, now)
    insert_arp!(dev_a, "192.0.2.11", "02:00:5e:00:01:11", "Vlan100", 100, now)
    insert_arp!(dev_a, "192.0.2.255", "ff:ff:ff:ff:ff:ff", "Vlan100", 100, now)

    insert_bgp_peer!(dev_a, "192.0.2.11", now)
    insert_bgp_peer!(dev_a, "192.0.2.254", now)
    insert_bgp_peer!(dev_b, "198.51.100.6", now)

    assert {:ok, tracks} = SubnetExplorer.explore(%{limit: 2, offset: 0})
    assert Enum.map(tracks, & &1.cidr) == ["192.0.2.0/24", "198.51.100.4/30"]

    [net_a, net_b] = tracks

    assert net_a.interface_count == 1
    assert net_a.arp_count == 2
    assert net_a.arp_only_count == 1
    assert Enum.map(net_a.arp_only_hosts, & &1.ip_address) == ["192.0.2.10"]
    assert net_a.routing_count == 2
    assert net_a.routing_entries == []
    assert net_a.observed_count == 3
    assert net_a.utilization_pct == Float.round(3 / 254 * 100.0, 2)

    assert net_b.interface_count == 1
    assert net_b.routing_count == 1
    assert net_b.routing_entries == []
    assert net_b.observed_count == 2
    assert net_b.utilization_pct == 100.0

    assert {:ok, [authorized_a]} =
             SubnetExplorer.explore(%{cidr: "192.0.2.0/24"}, include_routing_details: true)

    assert Enum.sort(Enum.map(authorized_a.routing_entries, & &1["peer_ip"])) == [
             "192.0.2.11",
             "192.0.2.254"
           ]

    # Searching by the MAC of an allocated interface (not ARP-only) must match
    # identically in both fleet exploration (before pagination) and single-prefix exploration.
    assert {:ok, [fleet_mac_match]} =
             SubnetExplorer.explore(%{q: "02:00:5e:00:01:11", limit: 1, offset: 0})

    assert fleet_mac_match.cidr == "192.0.2.0/24"

    assert {:ok, [single_mac_match]} =
             SubnetExplorer.explore(%{cidr: "192.0.2.0/24", q: "02:00:5e:00:01:11"})

    assert single_mac_match.cidr == "192.0.2.0/24"

    assert {:ok, []} =
             SubnetExplorer.explore(%{cidr: "192.0.2.0/24", q: "02:00:5e:99:99:99"})

    # Tracing an expanded IPv6 spelling must match a stored compressed IPv6 NDP entry and its FDB switchport.
    insert_arp!(dev_a, "2001:db8::1", "02:00:5e:00:06:01", "Vlan100", 100, now, 6)
    insert_fdb!(dev_a, 100, "02:00:5e:00:06:01", "Ethernet1/42", now)

    assert {:ok, trace} = SubnetExplorer.trace_endpoint("2001:0db8:0:0:0:0:0:1")
    assert Enum.any?(trace.arp_entries, &(&1["ip_address"] == "2001:db8::1"))
    assert Enum.any?(trace.switchports, &(&1["if_name"] == "Ethernet1/42"))
  end

  defp insert_device!(device_uid, ip, ts) do
    Repo.query!(
      """
      INSERT INTO platform.ocsf_devices (
        uid, ip, hostname, is_available, first_seen_time, last_seen_time, created_time, modified_time
      )
      VALUES ($1, $2, $1, true, $3, $3, $3, $3)
      ON CONFLICT (uid) DO NOTHING
      """,
      [device_uid, ip, ts]
    )
  end

  defp insert_config_revision!(device_uid, retrieved_at) do
    id = Ash.UUIDv7.generate()
    {:ok, bin_id} = Ecto.UUID.dump(id)

    Repo.query!(
      """
      INSERT INTO platform.network_config_revisions (
        id, device_uid, source, config_kind, retrieved_at, content_hash, body, inserted_at, updated_at
      )
      VALUES ($1, $2, 'snmp', 'running', $3, $4, 'synthetic', $3, $3)
      """,
      [bin_id, device_uid, retrieved_at, "hash-#{id}"]
    )

    bin_id
  end

  defp insert_interface_fact!(revision_id, device_uid, if_name, ipv4_prefix) do
    now = DateTime.utc_now()

    Repo.query!(
      """
      INSERT INTO platform.network_config_interface_facts (
        id, revision_id, device_uid, if_name, ipv4_prefix, shutdown, inserted_at, updated_at
      )
      VALUES (uuidv7(), $1, $2, $3, $4, false, $5, $5)
      """,
      [revision_id, device_uid, if_name, ipv4_prefix, now]
    )
  end

  defp insert_discovered_interface!(device_uid, if_uid, if_name, ips, ts) do
    Repo.query!(
      """
      INSERT INTO platform.discovered_interfaces (
        timestamp, device_id, interface_uid, device_ip, if_name, ip_addresses, metadata, created_at
      )
      VALUES ($1, $2, $3, '192.0.2.1', $4, $5, '{}'::jsonb, $1)
      ON CONFLICT (device_id, interface_uid) DO UPDATE SET
        timestamp = EXCLUDED.timestamp,
        if_name = EXCLUDED.if_name,
        ip_addresses = EXCLUDED.ip_addresses,
        created_at = EXCLUDED.created_at
      """,
      [ts, device_uid, if_uid, if_name, ips]
    )
  end

  defp insert_arp!(device_uid, ip, mac, if_name, vlan_id, ts, ip_version \\ 4) do
    Repo.query!(
      """
      INSERT INTO platform.device_arp_entries (
        id, device_uid, vrf, ip_address, ip_version, mac_address, if_name, vlan_id,
        entry_type, last_seen_generation, observed_at, metadata, inserted_at, updated_at
      )
      VALUES (uuidv7(), $1, 'default', $2, $7, $3, $4, $5, 'dynamic', 1, $6, '{}'::jsonb, $6, $6)
      """,
      [device_uid, ip, mac, if_name, vlan_id, ts, ip_version]
    )
  end

  defp insert_fdb!(device_uid, vlan_id, mac, if_name, ts) do
    Repo.query!(
      """
      INSERT INTO platform.device_fdb_entries (
        id, device_uid, vlan_id, mac_address, if_name, entry_status,
        last_seen_generation, observed_at, metadata, inserted_at, updated_at
      )
      VALUES (uuidv7(), $1, $2, $3, $4, 'learned', 1, $5, '{}'::jsonb, $5, $5)
      """,
      [device_uid, vlan_id, mac, if_name, ts]
    )
  end

  defp insert_bgp_peer!(device_uid, peer_ip, ts) do
    Repo.query!(
      """
      INSERT INTO platform.routing_bgp_peers (
        id, device_uid, vrf, peer_ip, remote_asn, state, source,
        address_families, observed_at, metadata, inserted_at, updated_at
      )
      VALUES (uuidv7(), $1, 'default', $2, 64500, 'established', 'snmp', '{}'::jsonb, $3, '{}'::jsonb, $3, $3)
      """,
      [device_uid, peer_ip, ts]
    )
  end
end
