defmodule ServiceRadar.NetworkDiscovery.L2InventoryTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.NetworkDiscovery.L2Inventory.Queries
  alias ServiceRadar.NetworkDiscovery.L2Inventory.SnapshotStore

  describe "SnapshotStore retention and bounding" do
    test "advances freshness for stable entries and prunes only absent entries past TTL" do
      t0 = ~U[2026-12-30 00:00:00Z]
      t1 = ~U[2026-12-31 02:00:00Z]

      existing = [
        %{
          mac_address: "02:00:5e:00:00:01",
          vlan_id: 100,
          if_name: "Ethernet1/1",
          observed_at: t0,
          last_seen_generation: 1
        },
        %{
          mac_address: "02:00:5e:00:00:02",
          vlan_id: 100,
          if_name: "Ethernet1/2",
          observed_at: t0,
          last_seen_generation: 1
        }
      ]

      observed = [
        %{mac_address: "02:00:5e:00:00:01", vlan_id: 100, if_name: "Ethernet1/1"}
      ]

      result =
        SnapshotStore.reconcile_retention(
          existing,
          observed,
          2,
          t1,
          86_400,
          &{&1.vlan_id, &1.mac_address, &1.if_name},
          true
        )

      assert length(result) == 1
      [retained] = result
      assert retained.mac_address == "02:00:5e:00:00:01"
      assert retained.last_seen_generation == 2
      assert retained.observed_at == t1
    end

    test "never evicts absent entries on an incomplete or truncated snapshot" do
      t0 = ~U[2026-12-30 00:00:00Z]
      t1 = ~U[2026-12-31 02:00:00Z]

      existing = [
        %{
          mac_address: "02:00:5e:00:00:01",
          vlan_id: 100,
          if_name: "Ethernet1/1",
          observed_at: t0,
          last_seen_generation: 1
        }
      ]

      result =
        SnapshotStore.reconcile_retention(
          existing,
          [],
          2,
          t1,
          86_400,
          &{&1.vlan_id, &1.mac_address, &1.if_name},
          false
        )

      assert length(result) == 1
    end

    test "bounds per-device snapshot rows and reports truncation" do
      rows = for i <- 1..5, do: %{mac_address: "02:00:5e:00:00:0#{i}"}

      {bounded, truncated?} =
        SnapshotStore.bound_rows(rows, :fdb_entries, caps: %{fdb_entries: 3})

      assert length(bounded) == 3
      assert truncated? == true
    end
  end

  describe "VLAN matrix name variation detection" do
    test "flags name_variation when switches disagree on VLAN name" do
      now = ~U[2026-12-31 12:00:00Z]

      rows = [
        %{
          device_uid: "sr:sw-1",
          vlan_id: 100,
          name: "CORP_DATA",
          status: "active",
          tagged_ports: ["Ethernet49/1"],
          untagged_ports: ["Ethernet1/1"],
          unique_mac_count: 20,
          observed_at: now
        },
        %{
          device_uid: "sr:sw-2",
          vlan_id: 100,
          name: "CORP-DATA",
          status: "active",
          tagged_ports: ["Ethernet49/1"],
          untagged_ports: ["Ethernet1/2"],
          unique_mac_count: 22,
          observed_at: now
        },
        %{
          device_uid: "sr:sw-1",
          vlan_id: 200,
          name: "MGMT",
          status: "active",
          tagged_ports: [],
          untagged_ports: ["Ethernet2/1"],
          unique_mac_count: 4,
          observed_at: now
        },
        %{
          device_uid: "sr:sw-2",
          vlan_id: 200,
          name: "MGMT",
          status: "active",
          tagged_ports: [],
          untagged_ports: ["Ethernet2/1"],
          unique_mac_count: 2,
          observed_at: now
        }
      ]

      [v100, v200] = Queries.build_vlan_matrix(rows)

      assert v100.vlan_id == 100
      assert v100.name_variation == true
      assert v100.switch_count == 2
      assert v100.unique_mac_count == 42
      assert v100.names == ["CORP-DATA", "CORP_DATA"]

      assert v200.vlan_id == 200
      assert v200.name_variation == false
      assert v200.unique_mac_count == 6
    end
  end
end
