defmodule ServiceRadar.NetworkDiscovery.L2InventoryTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Edge.Projectors.MapperL2Inventory
  alias Serviceradar.Edge.V1.AddonRecordV1
  alias Serviceradar.Edge.V1.EdgeRecordV1
  alias ServiceRadar.NetworkDiscovery.L2Inventory.Mac
  alias ServiceRadar.NetworkDiscovery.L2Inventory.Queries
  alias ServiceRadar.NetworkDiscovery.L2Inventory.SnapshotStore

  defmodule FakeRepo do
    def query(sql, params) do
      if pid = Process.get(:fake_repo_pid) do
        send(pid, {:sql_query, sql, params})
      end

      {:ok, %{num_rows: 1, rows: [], columns: []}}
    end
  end

  describe "SnapshotStore completeness gating and bounding" do
    test "incomplete, missing-complete, truncated, or failed snapshots never trigger DELETE on affected tables" do
      Process.put(:fake_repo_pid, self())

      # Missing complete flag defaults to false -> no DELETEs executed
      assert :ok =
               SnapshotStore.ingest_payload(
                 Jason.encode!(%{
                   "device_uid" => "sr:sw-1",
                   "generation" => 11,
                   "vlans" => []
                 }),
                 repo: FakeRepo
               )

      refute_receive {:sql_query, _, _}

      # Mapper wire shape: Complete=false with explicit completed_tables when FDB is truncated & ARP failed
      partial_snapshot = %{
        "device_uid" => "sr:sw-1",
        "generation" => 12,
        "complete" => false,
        "completed_tables" => ["vlans", "stp_ports", "lag_members"],
        "truncated" => %{"fdb_entries" => true},
        "failed_tables" => %{"arp_entries" => true}
      }

      assert :ok =
               SnapshotStore.ingest_payload(Jason.encode!(partial_snapshot),
                 repo: FakeRepo
               )

      deleted_tables =
        for _ <- 1..3 do
          assert_receive {:sql_query, sql, ["sr:sw-1", 12, _cutoff]}
          sql
        end

      refute Enum.any?(deleted_tables, &(&1 =~ "device_fdb_entries"))
      refute Enum.any?(deleted_tables, &(&1 =~ "device_arp_entries"))
      refute_receive {:sql_query, _, _}

      # Interrupted poll emits complete=false with empty completed_tables -> zero DELETEs
      interrupted_snapshot = %{
        "device_uid" => "sr:sw-1",
        "generation" => 13,
        "complete" => false,
        "completed_tables" => []
      }

      assert :ok =
               SnapshotStore.ingest_payload(Jason.encode!(interrupted_snapshot),
                 repo: FakeRepo
               )

      refute_receive {:sql_query, _, _}
    end

    test "MapperL2Inventory edge projector validates standing-grant AddonRecordV1 envelopes" do
      payload =
        Jason.encode!(%{
          "device_uid" => "sr:sw-edge-1",
          "generation" => 55,
          "complete" => true,
          "vlans" => []
        })

      env = %AddonRecordV1{
        addon_id: "mapper_l2_inventory",
        addon_version: "1",
        instance: "sr:sw-edge-1",
        seq: 55,
        payload: payload
      }

      body = AddonRecordV1.encode(env)

      record = %EdgeRecordV1{
        source_authorization: nil,
        payload_family: :EDGE_RECORD_PAYLOAD_FAMILY_RECORD_BATCH_V1,
        compression: :EDGE_RECORD_COMPRESSION_NONE,
        encoded_size: byte_size(body),
        uncompressed_size: byte_size(body),
        payload_sha256: :crypto.hash(:sha256, body),
        projected_row_count: 1,
        payload: body
      }

      assert {:ok, %AddonRecordV1{instance: "sr:sw-edge-1", seq: 55}} =
               MapperL2Inventory.decode(record)

      assert {:error, :mapper_l2_inventory_row_count} =
               MapperL2Inventory.decode(%{record | projected_row_count: 2})
    end

    test "prune_absent refuses to delete when complete is false or completed_generation is missing" do
      Process.put(:fake_repo_pid, self())

      assert {:ok, %{vlans: 0, fdb_entries: 0}} =
               SnapshotStore.prune_absent("sr:sw-1", repo: FakeRepo)

      assert {:ok, %{vlans: 0, fdb_entries: 0}} =
               SnapshotStore.prune_absent("sr:sw-1",
                 repo: FakeRepo,
                 complete: false,
                 completed_generation: 5
               )

      refute_receive {:sql_query, _, _}
    end

    test "bounds per-device snapshot rows and reports truncation" do
      rows = for i <- 1..5, do: %{mac_address: "02:00:5e:00:00:0#{i}"}

      {bounded, truncated?} =
        SnapshotStore.bound_rows(rows, :fdb_entries, caps: %{fdb_entries: 3})

      assert length(bounded) == 3
      assert truncated? == true
    end
  end

  describe "MAC canonicalization and pure VLAN matrix grouping" do
    test "canonicalizes colon, dash, dot, and bare hex MACs to one representation" do
      assert Mac.canonicalize("02005ECD20F3") == "02:00:5e:cd:20:f3"
      assert Mac.canonicalize("02-00-5E-CD-20-F3") == "02:00:5e:cd:20:f3"
      assert Mac.canonicalize("0200.5ecd.20f3") == "02:00:5e:cd:20:f3"
      assert Mac.canonicalize("02:00:5e:cd:20:f3") == "02:00:5e:cd:20:f3"
    end

    test "build_vlan_matrix flags name_variation across switches and defaults missing distinct counts to zero" do
      now = ~U[2026-12-31 12:00:00Z]

      rows = [
        %{
          device_uid: "sr:sw-1",
          vlan_id: 100,
          name: "CORP_DATA",
          status: "active",
          tagged_ports: ["Ethernet49/1"],
          untagged_ports: ["Ethernet1/1"],
          unique_mac_count: 2,
          observed_at: now
        },
        %{
          device_uid: "sr:sw-2",
          vlan_id: 100,
          name: "CORP-DATA",
          status: "active",
          tagged_ports: ["Ethernet49/1"],
          untagged_ports: ["Ethernet1/2"],
          unique_mac_count: 2,
          observed_at: now
        },
        %{
          device_uid: "sr:sw-1",
          vlan_id: 200,
          name: "MGMT",
          status: "active",
          tagged_ports: [],
          untagged_ports: ["Ethernet1/10"],
          unique_mac_count: 5,
          observed_at: now
        }
      ]

      [v100, v200] = Queries.build_vlan_matrix(rows, %{100 => 3})
      assert v100.name_variation == true
      assert v100.names == ["CORP-DATA", "CORP_DATA"]
      assert v100.switch_count == 2
      assert v100.unique_mac_count == 3

      assert v200.name_variation == false
      assert v200.unique_mac_count == 0
    end
  end
end
