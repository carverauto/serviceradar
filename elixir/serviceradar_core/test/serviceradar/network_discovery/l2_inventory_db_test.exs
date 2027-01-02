defmodule ServiceRadar.NetworkDiscovery.L2InventoryDbTest do
  use ServiceRadar.DataCase, async: true

  alias ServiceRadar.NetworkDiscovery.L2Inventory.Queries
  alias ServiceRadar.NetworkDiscovery.L2Inventory.SnapshotStore

  @moduletag :integration

  test "L2 snapshot ingestion enforces generation freshness and skips TTL pruning for truncated tables" do
    dev = "sr:l2-db-#{System.unique_integer([:positive])}"
    t1 = ~U[2026-12-30 10:00:00.000000Z]
    t_stale = ~U[2026-12-30 09:00:00.000000Z]
    t2 = DateTime.shift(t1, hour: 25)
    t3 = DateTime.shift(t2, hour: 25)

    # Gen 10 seeds VLAN 100 and two learned FDB entries
    assert :ok =
             SnapshotStore.ingest_payload(
               Jason.encode!(%{
                 "device_uid" => dev,
                 "generation" => 10,
                 "observed_at" => DateTime.to_iso8601(t1),
                 "complete" => true,
                 "vlans" => [
                   %{
                     "vlan_id" => 100,
                     "name" => "CORP_V10",
                     "status" => "active",
                     "tagged_ports" => nil,
                     "untagged_ports" => ["Ethernet1/1"]
                   },
                   %{
                     "vlan_id" => 200,
                     "name" => "LEGACY_VLAN",
                     "status" => "active",
                     "tagged_ports" => [],
                     "untagged_ports" => ["Ethernet1/2"]
                   }
                 ],
                 "fdb_entries" => [
                   %{
                     "vlan_id" => 100,
                     "mac_address" => "02005ECD20F3",
                     "if_name" => "Ethernet1/1",
                     "entry_status" => "learned"
                   },
                   %{
                     "vlan_id" => 100,
                     "mac_address" => "02005ECD20F4",
                     "if_name" => "Ethernet1/2",
                     "entry_status" => "learned"
                   }
                 ]
               }),
               now: t1
             )

    # Stale Gen 9 must NOT overwrite VLAN 100 name or generation
    assert :ok =
             SnapshotStore.ingest_payload(
               Jason.encode!(%{
                 "device_uid" => dev,
                 "generation" => 9,
                 "observed_at" => DateTime.to_iso8601(t_stale),
                 "complete" => true,
                 "vlans" => [
                   %{
                     "vlan_id" => 100,
                     "name" => "STALE_NAME",
                     "status" => "suspended",
                     "tagged_ports" => [],
                     "untagged_ports" => []
                   }
                 ]
               }),
               now: t1
             )

    vlans_after_stale = Queries.list_vlans(%{device_uid: dev, vlan_id: 100})

    assert [%{name: "CORP_V10", status: "active", tagged_ports: [], last_seen_generation: 10}] =
             vlans_after_stale

    # Gen 11 is truncated on fdb_entries, complete on vlans (only VLAN 100 observed) at t2 (>24h later):
    # VLAN 200 must be pruned, while both FDB entries MUST survive because fdb_entries was truncated.
    assert :ok =
             SnapshotStore.ingest_payload(
               Jason.encode!(%{
                 "device_uid" => dev,
                 "generation" => 11,
                 "observed_at" => DateTime.to_iso8601(t2),
                 "complete" => false,
                 "completed_tables" => ["vlans"],
                 "truncated" => %{"fdb_entries" => true},
                 "vlans" => [
                   %{
                     "vlan_id" => 100,
                     "name" => "CORP_V11",
                     "status" => "active",
                     "tagged_ports" => [],
                     "untagged_ports" => ["Ethernet1/1"]
                   }
                 ],
                 "fdb_entries" => [
                   %{
                     "vlan_id" => 100,
                     "mac_address" => "02:00:5e:cd:20:f3",
                     "if_name" => "Ethernet1/1",
                     "entry_status" => "learned"
                   }
                 ]
               }),
               now: t2
             )

    assert Enum.map(Queries.list_vlans(%{device_uid: dev}), & &1.vlan_id) == [100]

    assert Enum.map(Queries.list_fdb_entries(%{device_uid: dev}), & &1.mac_address) == [
             "02:00:5e:cd:20:f3",
             "02:00:5e:cd:20:f4"
           ]

    # Gen 12 is complete on all tables at t3 (>24h later) with only the first MAC:
    # the absent expired MAC 02:00:5e:cd:20:f4 is now safely pruned.
    assert :ok =
             SnapshotStore.ingest_payload(
               Jason.encode!(%{
                 "device_uid" => dev,
                 "generation" => 12,
                 "observed_at" => DateTime.to_iso8601(t3),
                 "complete" => true,
                 "vlans" => [
                   %{
                     "vlan_id" => 100,
                     "name" => "CORP_V12",
                     "status" => "active",
                     "tagged_ports" => [],
                     "untagged_ports" => ["Ethernet1/1"]
                   }
                 ],
                 "fdb_entries" => [
                   %{
                     "vlan_id" => 100,
                     "mac_address" => "02:00:5e:cd:20:f3",
                     "if_name" => "Ethernet1/1",
                     "entry_status" => "learned"
                   }
                 ]
               }),
               now: t3
             )

    assert Enum.map(Queries.list_fdb_entries(%{device_uid: dev}), & &1.mac_address) == [
             "02:00:5e:cd:20:f3"
           ]
  end

  test "list_vlan_matrix counts distinct learned MACs once across switches and excludes mgmt/self rows" do
    uniq = System.unique_integer([:positive])
    sw1 = "sr:vlan-sw1-#{uniq}"
    sw2 = "sr:vlan-sw2-#{uniq}"
    vid_a = 3000 + rem(uniq, 400)
    vid_b = vid_a + 1
    now = DateTime.utc_now()

    assert :ok =
             SnapshotStore.ingest_payload(
               Jason.encode!(%{
                 "device_uid" => sw1,
                 "generation" => 1,
                 "observed_at" => DateTime.to_iso8601(now),
                 "complete" => false,
                 "vlans" => [
                   %{
                     "vlan_id" => vid_a,
                     "name" => "CORP_DATA",
                     "status" => "active",
                     "tagged_ports" => ["Ethernet49/1"],
                     "untagged_ports" => ["Ethernet1/1"]
                   },
                   %{
                     "vlan_id" => vid_b,
                     "name" => "MGMT_ONLY",
                     "status" => "active",
                     "tagged_ports" => [],
                     "untagged_ports" => ["Ethernet1/10"]
                   }
                 ],
                 "fdb_entries" => [
                   %{
                     "vlan_id" => vid_a,
                     "mac_address" => "02:00:5e:00:00:01",
                     "if_name" => "Ethernet1/1",
                     "entry_status" => "learned"
                   },
                   %{
                     "vlan_id" => vid_a,
                     "mac_address" => "02:00:5e:00:00:02",
                     "if_name" => "Ethernet49/1",
                     "entry_status" => "learned"
                   },
                   %{
                     "vlan_id" => vid_a,
                     "mac_address" => "02:00:5e:00:00:ff",
                     "if_name" => "CPU",
                     "entry_status" => "mgmt"
                   },
                   %{
                     "vlan_id" => vid_b,
                     "mac_address" => "02:00:5e:00:00:fe",
                     "if_name" => "CPU",
                     "entry_status" => "self"
                   }
                 ]
               }),
               now: now
             )

    assert :ok =
             SnapshotStore.ingest_payload(
               Jason.encode!(%{
                 "device_uid" => sw2,
                 "generation" => 1,
                 "observed_at" => DateTime.to_iso8601(now),
                 "complete" => false,
                 "vlans" => [
                   %{
                     "vlan_id" => vid_a,
                     "name" => "CORP-DATA",
                     "status" => "active",
                     "tagged_ports" => ["Ethernet49/1"],
                     "untagged_ports" => ["Ethernet1/2"]
                   }
                 ],
                 "fdb_entries" => [
                   # Same MAC 02:00:5e:00:00:02 learned on sw2 as well -> must count once across fleet
                   %{
                     "vlan_id" => vid_a,
                     "mac_address" => "02:00:5e:00:00:02",
                     "if_name" => "Ethernet49/1",
                     "entry_status" => "learned"
                   },
                   %{
                     "vlan_id" => vid_a,
                     "mac_address" => "02:00:5e:00:00:03",
                     "if_name" => "Ethernet1/2",
                     "entry_status" => "learned"
                   }
                 ]
               }),
               now: now
             )

    [v_a] = Queries.list_vlan_matrix(%{vlan_id: vid_a})
    assert v_a.name_variation == true
    assert v_a.names == ["CORP-DATA", "CORP_DATA"]
    assert v_a.switch_count == 2
    assert v_a.unique_mac_count == 3

    [v_b] = Queries.list_vlan_matrix(%{vlan_id: vid_b})
    assert v_b.unique_mac_count == 0
  end

  test "persists link-local IPv6 NDP neighbors separately per interface with RFC 9562 UUIDv7 primary keys" do
    dev = "sr:ndp-ll-#{System.unique_integer([:positive])}"
    now = DateTime.utc_now()

    assert :ok =
             SnapshotStore.ingest_payload(
               Jason.encode!(%{
                 "device_uid" => dev,
                 "generation" => 1,
                 "observed_at" => DateTime.to_iso8601(now),
                 "complete" => true,
                 "arp_entries" => [
                   %{
                     "vrf" => "default",
                     "ip_address" => "fe80::1",
                     "ip_version" => 6,
                     "mac_address" => "02:00:5e:00:10:01",
                     "if_index" => 10,
                     "if_name" => "Ethernet1/10",
                     "entry_type" => "dynamic"
                   },
                   %{
                     "vrf" => "default",
                     "ip_address" => "fe80::1",
                     "ip_version" => 6,
                     "mac_address" => "02:00:5e:00:11:01",
                     "if_index" => 11,
                     "if_name" => "Ethernet1/11",
                     "entry_type" => "static"
                   }
                 ]
               }),
               now: now
             )

    entries = Queries.list_arp_entries(%{device_uid: dev})
    assert length(entries) == 2

    by_if = Map.new(entries, &{&1.if_name, &1})
    assert by_if["Ethernet1/10"].mac_address == "02:00:5e:00:10:01"
    assert by_if["Ethernet1/10"].entry_type == "dynamic"
    assert by_if["Ethernet1/11"].mac_address == "02:00:5e:00:11:01"
    assert by_if["Ethernet1/11"].entry_type == "static"

    for entry <- entries do
      assert String.at(entry.id, 14) == "7"
    end

    assert length(Queries.list_arp_entries(%{device_uid: dev, mac_address: "02:00:5e:00:10:01"})) ==
             1

    assert length(Queries.list_arp_entries(%{device_uid: dev, mac: "02:00:5e:00:10:01"})) == 2
  end

  test "VLAN upsert preserves prior unique_mac_count when FDB count is omitted and updates when observed zero" do
    dev = "sr:vlan-mac-#{System.unique_integer([:positive])}"
    t1 = ~U[2026-12-30 10:00:00.000000Z]
    t2 = ~U[2026-12-30 10:05:00.000000Z]
    t3 = ~U[2026-12-30 10:10:00.000000Z]

    assert :ok =
             SnapshotStore.ingest_payload(
               Jason.encode!(%{
                 "device_uid" => dev,
                 "generation" => 1,
                 "observed_at" => DateTime.to_iso8601(t1),
                 "complete" => true,
                 "vlans" => [
                   %{
                     "vlan_id" => 100,
                     "name" => "CORP",
                     "status" => "active",
                     "unique_mac_count" => 5
                   }
                 ]
               }),
               now: t1
             )

    assert :ok =
             SnapshotStore.ingest_payload(
               Jason.encode!(%{
                 "device_uid" => dev,
                 "generation" => 2,
                 "observed_at" => DateTime.to_iso8601(t2),
                 "complete" => false,
                 "vlans" => [
                   %{"vlan_id" => 100, "name" => "CORP", "status" => "active"}
                 ]
               }),
               now: t2
             )

    assert [%{unique_mac_count: 5}] = Queries.list_vlans(%{device_uid: dev, vlan_id: 100})

    assert :ok =
             SnapshotStore.ingest_payload(
               Jason.encode!(%{
                 "device_uid" => dev,
                 "generation" => 3,
                 "observed_at" => DateTime.to_iso8601(t3),
                 "complete" => true,
                 "vlans" => [
                   %{
                     "vlan_id" => 100,
                     "name" => "CORP",
                     "status" => "active",
                     "unique_mac_count" => 0
                   }
                 ]
               }),
               now: t3
             )

    assert [%{unique_mac_count: 0}] = Queries.list_vlans(%{device_uid: dev, vlan_id: 100})
  end
end
