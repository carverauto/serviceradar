defmodule ServiceRadar.NetworkDiscovery.MapperTopologyFenceDbTest do
  @moduledoc """
  Identity fence enforcement on `MapperResultsIngestor.ingest_topology/2`,
  `touch_topology_candidate/4`, and standalone `persist_role_metadata/2`.
  """

  use ServiceRadar.DataCase, async: false

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceIdentifier
  alias ServiceRadar.Inventory.IdentityReconciler
  alias ServiceRadar.Inventory.Interface
  alias ServiceRadar.Inventory.InterfaceSettings
  alias ServiceRadar.NetworkDiscovery.MapperResultsIngestor
  alias ServiceRadar.NetworkDiscovery.TopologyLink
  alias ServiceRadar.TestSupport

  require Ash.Query

  @moduletag :integration

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    actor = SystemActor.system(:mapper_topology_fence_db_test)
    test_pid = self()
    handler_id = "mapper-topology-fence-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach_many(
        handler_id,
        [
          [:serviceradar, :identity_fence, :stale],
          [:serviceradar, :identity_fence, :retained],
          [:serviceradar, :identity_fence, :abandoned]
        ],
        fn event, _measurements, metadata, _config ->
          if metadata[:pipeline] in [
               :mapper_topology,
               :mapper_topology_candidate,
               :mapper_role_metadata
             ] do
            send(test_pid, {:fence, List.last(event), metadata})
          end
        end,
        nil
      )

    on_exit(fn ->
      :telemetry.detach(handler_id)
      Application.delete_env(:serviceradar_core, :identity_fence_test_hooks)
    end)

    {:ok, actor: actor}
  end

  test "healthy topology batch commits links and interface settings without fence drift", ctx do
    %{actor: actor} = ctx
    local = seed_device!(actor, "192.0.2.10", "00:00:5e:00:53:10", "topo-a.example.com")
    peer = seed_device!(actor, "192.0.2.11", "00:00:5e:00:53:11", "topo-b.example.com")
    seed_interface!(actor, local.uid, local.ip, 1, "eth1")

    payload = Jason.encode!([topology_entry(local, peer, 1, "eth1")])
    assert :ok = MapperResultsIngestor.ingest_topology(payload, %{})

    assert [%{local_device_id: local_id, neighbor_device_id: peer_id}] =
             links_for_local!(local.uid, actor)

    assert local_id == local.uid
    assert peer_id == peer.uid

    assert {:ok, %InterfaceSettings{metrics_enabled: true}} =
             InterfaceSettings.get_by_interface(local.uid, "ifindex:1", actor: actor)

    local_uid = local.uid
    refute_received {:fence, :stale, %{pipeline: :mapper_topology, device_id: ^local_uid}}
    refute_received {:fence, :retained, %{pipeline: :mapper_topology, device_id: ^local_uid}}
    refute_received {:fence, :abandoned, %{pipeline: :mapper_topology, device_id: ^local_uid}}
  end

  test "an existing subnet edge leaves the router available for a WireGuard name match",
       %{actor: actor} do
    a = seed_device!(actor, "192.0.2.81", "00:00:5e:00:53:81", "router-a.example.com", 12)
    b = seed_device!(actor, "192.0.2.82", "00:00:5e:00:53:82", "router-b.example.com", 12)
    c = seed_device!(actor, "192.0.2.83", "00:00:5e:00:53:83", "router-c.example.com", 12)
    seed_interface!(actor, a.uid, a.ip, 1, "wg-pair", ["198.51.100.80"])
    seed_interface!(actor, b.uid, b.ip, 1, "wg-other", ["198.51.100.81"])
    seed_interface!(actor, c.uid, c.ip, 1, "wg-pair", ["198.51.100.90"])

    payload = Jason.encode!([topology_entry(b, a, 2, "eth2")])
    assert :ok = MapperResultsIngestor.ingest_topology(payload, %{})

    [local, peer] = Enum.sort([a.uid, c.uid])

    assert [%{protocol: "wireguard-derived", neighbor_device_id: ^peer}] =
             links_for_local!(local, actor)
  end

  test "a redirected WireGuard tunnel keeps one canonical direction on replay", %{actor: actor} do
    [source, peer, survivor] =
      Enum.sort_by(
        [
          seed_device!(actor, "192.0.2.91", "00:00:5e:00:53:91", "router-d.example.com", 12),
          seed_device!(actor, "192.0.2.92", "00:00:5e:00:53:92", "router-e.example.com", 12),
          seed_device!(actor, "192.0.2.93", "00:00:5e:00:53:93", "router-f.example.com", 12)
        ],
        & &1.uid
      )

    anchor = seed_device!(actor, "192.0.2.94", "00:00:5e:00:53:94", "switch-a.example.com")
    seed_interface!(actor, source.uid, source.ip, 1, "wg-source", ["198.51.100.92"])
    seed_interface!(actor, peer.uid, peer.ip, 1, "wg-peer", ["198.51.100.93"])

    once(fn ->
      assert :ok =
               IdentityReconciler.merge_devices(source.uid, survivor.uid,
                 actor: actor,
                 reason: "manual_merge"
               )
    end)

    payload = Jason.encode!([topology_entry(anchor, peer, 2, "eth2")])

    for _ <- 1..2 do
      assert :ok = MapperResultsIngestor.ingest_topology(payload, %{})
      assert [] = links_for_local!(survivor.uid, actor)
      assert [link] = links_for_local!(peer.uid, actor)
      assert link.protocol == "wireguard-derived"
      assert link.local_device_ip == peer.ip
      assert link.local_if_name == "wg-peer"
      assert link.neighbor_device_id == survivor.uid
      assert link.neighbor_mgmt_addr == survivor.ip
      assert link.neighbor_port_id == "wg-source"
    end
  end

  test "redirected LLDP evidence replaces an inferred tunnel and uses the router relation",
       %{actor: actor} do
    local = seed_device!(actor, "192.0.2.95", "00:00:5e:00:53:95", "local.example.com", 12)
    router = seed_device!(actor, "192.0.2.96", "00:00:5e:00:53:96", "router.example.com", 12)

    source =
      seed_device!(actor, "192.0.2.97", "00:00:5e:00:53:97", nil, 0, %{
        "identity_state" => "provisional"
      })

    seed_interface!(actor, local.uid, local.ip, 1, "wg-left", ["198.51.100.94"])
    seed_interface!(actor, router.uid, router.ip, 1, "wg-right", ["198.51.100.95"])

    once(fn ->
      assert :ok =
               IdentityReconciler.merge_devices(source.uid, router.uid,
                 actor: actor,
                 reason: "manual_merge"
               )
    end)

    payload = Jason.encode!([topology_entry(local, source, 2, "eth2")])
    assert :ok = MapperResultsIngestor.ingest_topology(payload, %{})
    assert [] = links_for_local!(router.uid, actor)
    assert [link] = links_for_local!(local.uid, actor)
    assert link.neighbor_device_id == router.uid
    assert link.metadata["relation_family"] == "CONNECTS_TO"
  end

  test "concurrent merge between pin and write redirects links and interface settings to survivor",
       ctx do
    %{actor: actor} = ctx
    source = seed_device!(actor, "192.0.2.20", "00:00:5e:00:53:20", "topo-src.example.com")
    survivor = seed_device!(actor, "192.0.2.21", "00:00:5e:00:53:21", "topo-dst.example.com")
    peer = seed_device!(actor, "192.0.2.22", "00:00:5e:00:53:22", "topo-peer.example.com")
    seed_interface!(actor, source.uid, source.ip, 2, "eth2")

    once(fn ->
      assert :ok =
               IdentityReconciler.merge_devices(source.uid, survivor.uid,
                 actor: actor,
                 reason: "manual_merge"
               )
    end)

    payload = Jason.encode!([topology_entry(source, peer, 2, "eth2")])
    assert :ok = MapperResultsIngestor.ingest_topology(payload, %{})

    source_uid = source.uid
    assert_receive {:fence, :stale, %{pipeline: :mapper_topology, device_id: ^source_uid}}
    refute_received {:fence, :abandoned, %{pipeline: :mapper_topology, device_id: ^source_uid}}

    assert links_for_local!(source.uid, actor) == []

    assert [%{local_device_id: survivor_id, neighbor_device_id: peer_id}] =
             links_for_local!(survivor.uid, actor)

    assert survivor_id == survivor.uid
    assert peer_id == peer.uid

    assert {:ok, %InterfaceSettings{metrics_enabled: true}} =
             InterfaceSettings.get_by_interface(survivor.uid, "ifindex:2", actor: actor)
  end

  test "withheld LLDP evidence cannot suppress a healthy FDB attachment", %{actor: actor} do
    local = seed_device!(actor, "192.0.2.71", "00:00:5e:00:53:41", "switch.example.com")
    retired = seed_device!(actor, "192.0.2.72", "00:00:5e:00:53:42", "retired.example.com")

    peer =
      seed_device!(actor, "192.0.2.73", "00:00:5e:00:53:43", nil, 0, %{
        "identity_state" => "provisional"
      })

    {:ok, _} = Device.soft_delete(retired, "ui_delete", "operator", actor: actor)

    fdb =
      local
      |> topology_entry(peer, 1, "eth1")
      |> Map.put("protocol", "SNMP-L2")
      |> Map.put("metadata", %{"source" => "snmp-arp-fdb", "evidence_class" => "inferred-segment"})

    payload = Jason.encode!([topology_entry(retired, peer, 2, "eth2"), fdb])
    assert :ok = MapperResultsIngestor.ingest_topology(payload, %{})
    assert [] = links_for_local!(retired.uid, actor)
    assert [link] = links_for_local!(local.uid, actor)
    assert link.neighbor_device_id == peer.uid
    assert link.metadata["relation_family"] == "ATTACHED_TO"
  end

  test "operator deletion between pin and write withholds the tombstoned link without affecting siblings",
       ctx do
    %{actor: actor} = ctx
    healthy = seed_device!(actor, "198.51.100.10", "00:00:5e:00:53:30", "keep.example.com")
    victim = seed_device!(actor, "198.51.100.11", "00:00:5e:00:53:31", "drop.example.com")
    peer = seed_device!(actor, "198.51.100.12", "00:00:5e:00:53:32", "peer.example.com")

    once(fn ->
      {:ok, current} = Device.get_by_uid(victim.uid, false, actor: actor)
      assert {:ok, _} = Device.soft_delete(current, "ui_delete", "operator", actor: actor)
    end)

    payload =
      Jason.encode!([
        topology_entry(healthy, peer, 1, "eth1"),
        topology_entry(victim, peer, 1, "eth1")
      ])

    assert :ok = MapperResultsIngestor.ingest_topology(payload, %{})

    victim_uid = victim.uid
    healthy_uid = healthy.uid
    assert_receive {:fence, :stale, %{pipeline: :mapper_topology, device_id: ^victim_uid}}
    assert_receive {:fence, :retained, %{pipeline: :mapper_topology, device_id: ^victim_uid}}
    refute_received {:fence, :stale, %{pipeline: :mapper_topology, device_id: ^healthy_uid}}

    assert [_] = links_for_local!(healthy.uid, actor)
    assert links_for_local!(victim.uid, actor) == []
  end

  test "unmerge between canonical lookup and retry pin abandons redirected link without writing to survivor",
       ctx do
    %{actor: actor} = ctx
    source = seed_device!(actor, "192.0.2.30", "00:00:5e:00:53:40", "unmerge-src.example.com")
    survivor = seed_device!(actor, "192.0.2.31", "00:00:5e:00:53:41", "unmerge-dst.example.com")
    peer = seed_device!(actor, "192.0.2.32", "00:00:5e:00:53:42", "unmerge-peer.example.com")
    stable = seed_device!(actor, "192.0.2.33", "00:00:5e:00:53:43", "stable.example.com")

    Application.put_env(:serviceradar_core, :identity_fence_test_hooks, %{
      mapper_topology_after_pin:
        once_fun(fn ->
          assert :ok =
                   IdentityReconciler.merge_devices(source.uid, survivor.uid,
                     actor: actor,
                     reason: "manual_merge"
                   )
        end),
      mapper_topology_before_retry_pin:
        once_fun(fn ->
          assert :ok = IdentityReconciler.unmerge_device(source.uid, actor: actor)
        end)
    })

    payload =
      Jason.encode!([
        topology_entry(source, peer, 1, "eth1"),
        topology_entry(survivor, peer, 2, "eth2"),
        topology_entry(stable, peer, 3, "eth3")
      ])

    assert :ok = MapperResultsIngestor.ingest_topology(payload, %{})

    source_uid = source.uid
    assert_receive {:fence, :stale, %{pipeline: :mapper_topology, device_id: ^source_uid}}
    assert_receive {:fence, :abandoned, %{pipeline: :mapper_topology, device_id: ^source_uid}}

    assert links_for_local!(source.uid, actor) == []
    assert links_for_local!(survivor.uid, actor) == []
    assert [%{local_if_index: 3}] = links_for_local!(stable.uid, actor)
  end

  test "second revision bump during retry abandons affected link without failing healthy siblings",
       ctx do
    %{actor: actor} = ctx
    healthy = seed_device!(actor, "198.51.100.20", "00:00:5e:00:53:50", "stable.example.com")
    churning = seed_device!(actor, "198.51.100.21", "00:00:5e:00:53:51", "storm.example.com")
    peer = seed_device!(actor, "198.51.100.22", "00:00:5e:00:53:52", "peer2.example.com")

    hook(fn ->
      {:ok, current} = Device.get_by_uid(churning.uid, false, actor: actor)
      assert {:ok, _} = Device.bump_identity_revision(current, actor: actor)
    end)

    payload =
      Jason.encode!([
        topology_entry(healthy, peer, 1, "eth1"),
        topology_entry(churning, peer, 1, "eth1")
      ])

    assert :ok = MapperResultsIngestor.ingest_topology(payload, %{})

    churning_uid = churning.uid
    assert_receive {:fence, :stale, %{pipeline: :mapper_topology, device_id: ^churning_uid}}
    assert_receive {:fence, :abandoned, %{pipeline: :mapper_topology, device_id: ^churning_uid}}

    assert [_] = links_for_local!(healthy.uid, actor)
    assert links_for_local!(churning.uid, actor) == []
  end

  test "touch_topology_candidate/4 does not mutate retained or merged tombstones", ctx do
    %{actor: actor} = ctx
    deleted = seed_device!(actor, "198.51.100.30", "00:00:5e:00:53:60", "deleted.example.com")
    {:ok, deleted} = Device.soft_delete(deleted, "ui_delete", "operator", actor: actor)

    assert {:error, :retained_tombstone} =
             MapperResultsIngestor.touch_topology_candidate(
               deleted.uid,
               "198.51.100.30",
               %{"topology_last_seen_at" => "2026-12-26T00:00:00Z"},
               actor
             )

    {:ok, reloaded} = Device.get_by_uid(deleted.uid, true, actor: actor)
    refute Map.has_key?(reloaded.metadata || %{}, "topology_last_seen_at")
    deleted_uid = deleted.uid

    assert_receive {:fence, :retained,
                    %{pipeline: :mapper_topology_candidate, device_id: ^deleted_uid}}

    source = seed_device!(actor, "198.51.100.31", "00:00:5e:00:53:61", "source.example.com")
    target = seed_device!(actor, "198.51.100.32", "00:00:5e:00:53:62", "target.example.com")
    merged = merge_source!(source, target, actor)

    assert {:error, :identity_fence_stale} =
             MapperResultsIngestor.touch_topology_candidate(
               source.uid,
               source.ip,
               %{"topology_last_seen_at" => "2026-12-26T00:00:00Z"},
               actor
             )

    assert_unchanged_tombstone(merged, actor)
  end

  test "standalone persist_role_metadata/2 withholds tombstoned and merged devices", ctx do
    %{actor: actor} = ctx
    live = seed_device!(actor, "198.51.100.40", "00:00:5e:00:53:70", "role-live.example.com")
    deleted = seed_device!(actor, "198.51.100.41", "00:00:5e:00:53:71", "role-del.example.com")
    {:ok, deleted} = Device.soft_delete(deleted, "ui_delete", "operator", actor: actor)
    source = seed_device!(actor, "198.51.100.42", "00:00:5e:00:53:72", "source.example.com")
    target = seed_device!(actor, "198.51.100.43", "00:00:5e:00:53:73", "target.example.com")

    Application.put_env(:serviceradar_core, :identity_fence_test_hooks, %{
      mapper_role_before_pin: fn ->
        send(self(), {:merged, merge_source!(source, target, actor)})
      end
    })

    role = %{role: "switch_l2", confidence: 80, source: "mapper_interfaces"}

    assert :ok =
             MapperResultsIngestor.persist_role_metadata(
               [
                 %{device_id: live.uid, role: role},
                 %{device_id: deleted.uid, role: role},
                 %{device_id: source.uid, role: role}
               ],
               actor
             )

    {:ok, live_after} = Device.get_by_uid(live.uid, false, actor: actor)
    {:ok, del_after} = Device.get_by_uid(deleted.uid, true, actor: actor)
    assert live_after.metadata["device_role"] == "switch_l2"
    refute Map.has_key?(del_after.metadata || %{}, "device_role")

    source_uid = source.uid
    assert_received {:merged, merged}

    assert_received {:fence, :stale,
                     %{pipeline: :mapper_role_metadata, device_id: ^source_uid, pin: :merged}}

    assert_unchanged_tombstone(merged, actor)
  end

  defp merge_source!(source, target, actor) do
    assert :ok =
             IdentityReconciler.merge_devices(source.uid, target.uid,
               actor: actor,
               reason: "manual_merge"
             )

    {:ok, merged} = Device.get_by_uid(source.uid, true, actor: actor)
    assert merged.deleted_reason == "merged"
    merged
  end

  defp assert_unchanged_tombstone(merged, actor) do
    {:ok, current} = Device.get_by_uid(merged.uid, true, actor: actor)
    assert current.deleted_at == merged.deleted_at
    assert current.metadata == merged.metadata
    assert current.discovery_sources == merged.discovery_sources
    assert current.ip == merged.ip
  end

  defp seed_device!(actor, ip, mac, hostname, type_id \\ 0, metadata \\ %{}) do
    uid = "sr:" <> Ecto.UUID.generate()
    normalized_mac = mac |> String.replace(":", "") |> String.upcase()

    {:ok, device} =
      Device
      |> Ash.Changeset.for_create(:create, %{
        uid: uid,
        ip: ip,
        hostname: hostname,
        type_id: type_id,
        metadata: metadata,
        discovery_sources: ["mapper"]
      })
      |> Ash.create(actor: actor)

    {:ok, _identifier} =
      DeviceIdentifier
      |> Ash.Changeset.for_create(:register, %{
        device_id: uid,
        identifier_type: :mac,
        identifier_value: normalized_mac,
        partition: "default"
      })
      |> Ash.create(actor: actor)

    device
  end

  defp seed_interface!(actor, device_id, device_ip, if_index, if_name, ips \\ []) do
    now = DateTime.truncate(DateTime.utc_now(), :microsecond)

    {:ok, _iface} =
      Interface
      |> Ash.Changeset.for_create(:create, %{
        timestamp: now,
        device_id: device_id,
        interface_uid: "ifindex:#{if_index}",
        device_ip: device_ip,
        if_index: if_index,
        if_name: if_name,
        ip_addresses: ips,
        if_type: 6,
        available_metrics: [
          %{"name" => "ifInOctets", "oid" => ".1.3.6.1.2.1.2.2.1.10"},
          %{"name" => "ifInUcastPkts", "oid" => ".1.3.6.1.2.1.2.2.1.11"},
          %{"name" => "ifOutOctets", "oid" => ".1.3.6.1.2.1.2.2.1.16"},
          %{"name" => "ifOutUcastPkts", "oid" => ".1.3.6.1.2.1.2.2.1.17"}
        ],
        created_at: now
      })
      |> Ash.create(actor: actor)
  end

  defp topology_entry(local, neighbor, if_index, if_name) do
    now = DateTime.truncate(DateTime.utc_now(), :microsecond)

    %{
      "timestamp" => DateTime.to_iso8601(now),
      "protocol" => "LLDP",
      "agent_id" => "agent-topo-fence",
      "gateway_id" => "agent-topo-fence",
      "partition" => "default",
      "local_device_id" => local.uid,
      "local_device_ip" => local.ip,
      "local_if_index" => if_index,
      "local_if_name" => if_name,
      "neighbor_device_id" => neighbor.uid,
      "neighbor_port_id" => "eth0",
      "neighbor_system_name" => neighbor.hostname,
      "neighbor_mgmt_addr" => neighbor.ip,
      "metadata" => %{"source" => "lldp"}
    }
  end

  defp links_for_local!(device_id, actor) do
    TopologyLink
    |> Ash.Query.filter(local_device_id == ^device_id)
    |> Ash.read!(actor: actor)
  end

  defp once(fun), do: hook(once_fun(fun))

  defp once_fun(fun) do
    fired = :atomics.new(1, [])

    fn ->
      if :atomics.compare_exchange(fired, 1, 0, 1) == :ok, do: fun.()
    end
  end

  defp hook(fun) do
    Application.put_env(:serviceradar_core, :identity_fence_test_hooks, %{
      mapper_topology_after_pin: fun
    })
  end
end
