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

      case Process.get(:fake_repo_query_fn) do
        fun when is_function(fun, 2) -> fun.(sql, params)
        _ -> {:ok, %{num_rows: 1, rows: [], columns: []}}
      end
    end

    def all(_query) do
      Process.get(:fake_repo_all_rows, [])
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

    test "list_device_neighbours returns distinct ids and falls back past empty strings to chassis_id and port_descr" do
      Process.put(:fake_repo_all_rows, [
        %{
          id: "01944f00-0000-7000-8000-000000000001",
          protocol: "lldp",
          local_if_name: "Ethernet1/1",
          neighbor_system_name: "",
          neighbor_device_id: "",
          neighbor_chassis_id: "02:00:5e:00:00:aa",
          neighbor_port_id: "",
          neighbor_port_descr: "swp1",
          neighbor_mgmt_addr: ""
        },
        %{
          id: "01944f00-0000-7000-8000-000000000002",
          protocol: "lldp",
          local_if_name: "Ethernet1/1",
          neighbor_system_name: "   ",
          neighbor_device_id: " ",
          neighbor_chassis_id: "02:00:5e:00:00:bb",
          neighbor_port_id: "",
          neighbor_port_descr: "swp2",
          neighbor_mgmt_addr: "192.0.2.20"
        }
      ])

      [first, second] = Queries.list_device_neighbours("sr:sw-1", repo: FakeRepo)

      assert first.id == "01944f00-0000-7000-8000-000000000001"
      assert first.neighbor_name == nil
      assert first.neighbor_id == "02:00:5e:00:00:aa"
      assert first.neighbor_port == "swp1"
      assert first.neighbor_ip == nil

      assert second.id == "01944f00-0000-7000-8000-000000000002"
      assert second.neighbor_name == nil
      assert second.neighbor_id == "02:00:5e:00:00:bb"
      assert second.neighbor_port == "swp2"
      assert second.neighbor_ip == "192.0.2.20"
    after
      Process.delete(:fake_repo_all_rows)
    end

    test "upsert_vlans omits unique_mac_count from conflict updates when incoming count is nil" do
      Process.put(:fake_repo_pid, self())

      assert :ok =
               SnapshotStore.ingest_payload(
                 Jason.encode!(%{
                   "device_uid" => "sr:sw-1",
                   "generation" => 20,
                   "complete" => false,
                   "vlans" => [
                     %{"vlan_id" => 100, "name" => "CORP", "status" => "active"},
                     %{
                       "vlan_id" => 200,
                       "name" => "ZEROED",
                       "status" => "active",
                       "unique_mac_count" => 0
                     }
                   ]
                 }),
                 repo: FakeRepo
               )

      assert_receive {:sql_query, sql_with, _params_with}
      assert sql_with =~ "unique_mac_count = CASE"

      assert_receive {:sql_query, sql_without, _params_without}
      refute sql_without =~ "unique_mac_count ="
    end

    test "ingest_payload and ingest_snapshot resolve mapper mac- device_uid to canonical sr: UID for upserts and prune_absent" do
      Process.put(:fake_repo_pid, self())
      canonical = "sr:00000000-0000-4000-8000-0000000000a1"

      Process.put(:fake_repo_query_fn, fn sql, params ->
        if sql =~ "FROM platform.device_identifiers" and params == ["02AABBCCDDEE"] do
          {:ok, %{num_rows: 1, rows: [[canonical]], columns: ["uid"]}}
        else
          {:ok, %{num_rows: 1, rows: [], columns: []}}
        end
      end)

      assert :ok =
               SnapshotStore.ingest_payload(
                 Jason.encode!(%{
                   "device_uid" => "mac-02aabbccddee",
                   "generation" => 42,
                   "complete" => false,
                   "completed_tables" => ["vlans"],
                   "vlans" => [%{"vlan_id" => 10, "name" => "DATA", "status" => "active"}]
                 }),
                 repo: FakeRepo
               )

      assert_receive {:sql_query, lookup_sql, ["02AABBCCDDEE"]}
      assert lookup_sql =~ "FROM platform.device_identifiers"

      assert_receive {:sql_query, insert_sql, [^canonical | _]}
      assert insert_sql =~ "INSERT INTO platform.device_vlans"

      assert_receive {:sql_query, delete_sql, [^canonical, 42, _cutoff]}
      assert delete_sql =~ "DELETE FROM platform.device_vlans"

      refute_receive {:sql_query, _, _}

      assert {:ok, %{device_uid: ^canonical}} =
               SnapshotStore.ingest_snapshot(
                 "mac-02aabbccddee",
                 43,
                 %{"vlans" => [%{"vlan_id" => 10, "name" => "DATA", "status" => "active"}]},
                 repo: FakeRepo
               )

      assert_receive {:sql_query, lookup_sql_2, ["02AABBCCDDEE"]}
      assert lookup_sql_2 =~ "FROM platform.device_identifiers"
      assert_receive {:sql_query, insert_sql_2, [^canonical | _]}
      assert insert_sql_2 =~ "INSERT INTO platform.device_vlans"
    after
      Process.delete(:fake_repo_query_fn)
    end
  end
end
