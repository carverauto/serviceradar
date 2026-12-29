defmodule ServiceRadar.SweepJobs.SweepResultsAddressResolutionE2ETest do
  use ServiceRadar.DataCase, async: false

  import ServiceRadar.TestSupport.SweepResultsFixtures

  alias ServiceRadar.Identity.DeviceAliasState
  alias ServiceRadar.Identity.IdentityCache
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.SweepJobs.SweepGroup
  alias ServiceRadar.SweepJobs.SweepResultsIngestor

  require Ash.Query

  @moduletag :integration

  setup_all :start_sweep_core
  setup :sweep_context

  test "ingest results resolves active device when cache contains stale duplicate IP record", %{
    actor: actor,
    agent_id: agent_id
  } do
    unique_id = Ash.UUID.generate()
    ip = unique_ip("duplicate-active-ip-#{unique_id}")
    partition = "default"

    {:ok, device} =
      Device
      |> Ash.Changeset.for_create(
        :create,
        %{
          uid: "device-duplicate-active-ip-#{unique_id}",
          ip: ip,
          hostname: "authoritative-#{unique_id}",
          discovery_sources: ["armis"],
          is_available: false
        },
        actor: actor
      )
      |> Ash.create()

    IdentityCache.put(ip, %{
      canonical_device_id: "sr:stale-duplicate-active-ip-#{unique_id}",
      partition: partition,
      metadata_hash: nil,
      attributes: %{"ip" => ip, "partition" => partition},
      updated_at: DateTime.utc_now()
    })

    on_exit(fn -> IdentityCache.delete(ip) end)

    {:ok, group} =
      SweepGroup
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Sweep Duplicate Active IP #{unique_id}",
          partition: partition,
          agent_ids: []
        },
        actor: actor
      )
      |> Ash.create()

    assert {:ok, stats} =
             SweepResultsIngestor.ingest_results(
               [%{"host_ip" => ip, "hostname" => "sweep-#{unique_id}", "available" => true}],
               Ash.UUID.generate(),
               actor: actor,
               sweep_group_id: group.id,
               agent_id: agent_id,
               authenticated_agent_id: agent_id,
               authenticated_partition_id: partition,
               config_version: "hash-duplicate-active-ip-#{unique_id}"
             )

    assert stats.devices_created == 0
    assert stats.devices_updated == 1

    assert {:ok, device_page} =
             Device
             |> Ash.Query.for_read(:read, %{include_deleted: true})
             |> Ash.Query.filter(ip == ^ip)
             |> Ash.read(actor: actor)

    [resolved] = results_from(device_page)

    assert resolved.uid == device.uid
    assert resolved.is_available
    assert is_nil(resolved.deleted_at)
  end

  test "ingest results restores soft-deleted non-sweep device resolved by IP", %{
    actor: actor,
    agent_id: agent_id
  } do
    unique_id = Ash.UUID.generate()
    ip = unique_ip("restore-deleted-#{unique_id}")
    partition = "default"

    {:ok, device} =
      Device
      |> Ash.Changeset.for_create(
        :create,
        %{
          uid: "device-restore-deleted-#{unique_id}",
          ip: ip,
          hostname: "deleted-#{unique_id}",
          discovery_sources: ["armis"],
          is_available: false
        },
        actor: actor
      )
      |> Ash.create()

    assert {:ok, _deleted} =
             device
             |> Ash.Changeset.for_update(
               :soft_delete,
               %{deleted_reason: "test", deleted_by: "sweep_results_flow_e2e"},
               actor: actor
             )
             |> Ash.update()

    {:ok, group} =
      SweepGroup
      |> Ash.Changeset.for_create(
        :create,
        %{name: "Sweep Restore Deleted #{unique_id}", partition: partition, agent_ids: []},
        actor: actor
      )
      |> Ash.create()

    assert {:ok, stats} =
             SweepResultsIngestor.ingest_results(
               [%{"host_ip" => ip, "hostname" => "restored-#{unique_id}", "available" => true}],
               Ash.UUID.generate(),
               actor: actor,
               sweep_group_id: group.id,
               agent_id: agent_id,
               authenticated_agent_id: agent_id,
               authenticated_partition_id: partition,
               config_version: "hash-restore-deleted-#{unique_id}"
             )

    assert stats.devices_created == 0
    assert stats.devices_updated == 1

    assert {:ok, restored_page} =
             Device
             |> Ash.Query.for_read(:read, %{include_deleted: true})
             |> Ash.Query.filter(uid == ^device.uid)
             |> Ash.read(actor: actor)

    [restored] = results_from(restored_page)

    assert is_nil(restored.deleted_at)
    assert is_nil(restored.deleted_by)
    assert is_nil(restored.deleted_reason)
    assert restored.is_available
  end

  # A soft-deleted device is the holder of last resort: with no live holder, the address still
  # resolves to it, through any of its holds (here a detected alias, the last one considered),
  # so the sweep restores it and does not seed a new device. The answer is evidence for a
  # deleted device, so it does not confirm that device's detected alias.
  test "a sweep restores the soft-deleted alias holder of an address without confirming the alias",
       %{
         actor: actor,
         agent_id: agent_id
       } do
    unique_id = Ash.UUID.generate()
    ip = doc_ip("tombstone-alias-#{unique_id}", "192.0.2")

    tombstone =
      reporter_device!(actor, unique_id, "tombstone-alias", false,
        ip: doc_ip("tombstone-primary-#{unique_id}", "198.51.100"),
        discovery_sources: ["armis"]
      )

    assert {:ok, detected} =
             DeviceAliasState.create_detected(
               %{
                 device_id: tombstone.uid,
                 partition: "default",
                 alias_type: :ip,
                 alias_value: ip,
                 metadata: %{}
               },
               actor: actor
             )

    assert {:ok, _deleted} =
             Device.soft_delete(tombstone, "test", "sweep_results_flow_e2e", actor: actor)

    register_reporter!(actor, agent_id)
    group = reporter_group!(actor, unique_id, "tombstone-alias", [], %{static_targets: [ip]})

    assert {:ok, stats} = ingest_report(actor, group.id, agent_id, available_result(ip))

    assert %{devices_created: 0, devices_updated: 1} = stats
    assert [] = devices_at(actor, ip)

    restored = include_deleted_device!(actor, tombstone.uid)

    assert Map.take(restored, [:deleted_at, :deleted_by, :deleted_reason, :is_available]) ==
             %{deleted_at: nil, deleted_by: nil, deleted_reason: nil, is_available: true}

    assert {:ok, alias_after} = Ash.get(DeviceAliasState, detected.id, actor: actor)

    assert Map.take(alias_after, [:state, :sighting_count]) ==
             Map.take(detected, [:state, :sighting_count])
  end

  test "an unanswered probe neither confirms nor refreshes a detected alias", %{
    actor: actor,
    agent_id: agent_id
  } do
    unique_id = Ash.UUID.generate()
    ip = doc_ip("unanswered-alias-#{unique_id}", "192.0.2")

    holder =
      reporter_device!(actor, unique_id, "unanswered-alias", true,
        ip: doc_ip("unanswered-primary-#{unique_id}", "198.51.100")
      )

    assert {:ok, detected} =
             DeviceAliasState.create_detected(
               %{
                 device_id: holder.uid,
                 partition: "default",
                 alias_type: :ip,
                 alias_value: ip,
                 metadata: %{}
               },
               actor: actor
             )

    register_reporter!(actor, agent_id)
    group = reporter_group!(actor, unique_id, "unanswered-alias", [])

    assert {:ok, _stats} = ingest_report(actor, group.id, agent_id, unavailable_result(ip))

    assert {:ok, after_unanswered} = Ash.get(DeviceAliasState, detected.id, actor: actor)

    assert Map.take(after_unanswered, [:state, :sighting_count, :last_seen_at]) ==
             Map.take(detected, [:state, :sighting_count, :last_seen_at])

    # The same reporter's answer does confirm it, so the gate above is the answer.
    assert {:ok, _stats} = ingest_report(actor, group.id, agent_id, available_result(ip))
    assert {:ok, %{state: :confirmed}} = Ash.get(DeviceAliasState, detected.id, actor: actor)
  end

  test "ingest results ignores stale cache after active device IP changes", %{
    actor: actor,
    agent_id: agent_id
  } do
    unique_id = Ash.UUID.generate()
    old_ip = unique_ip("changed-old-#{unique_id}")
    new_ip = unique_ip("changed-new-#{unique_id}")
    partition = "default"

    {:ok, device} =
      Device
      |> Ash.Changeset.for_create(
        :create,
        %{
          uid: "device-changed-ip-#{unique_id}",
          ip: old_ip,
          hostname: "changed-ip-#{unique_id}",
          discovery_sources: ["netbox"],
          is_available: true
        },
        actor: actor
      )
      |> Ash.create()

    IdentityCache.put(old_ip, %{
      canonical_device_id: device.uid,
      partition: partition,
      metadata_hash: nil,
      attributes: %{"ip" => old_ip, "partition" => partition},
      updated_at: DateTime.utc_now()
    })

    on_exit(fn -> IdentityCache.delete(old_ip) end)

    assert {:ok, _updated} =
             device
             |> Ash.Changeset.for_update(:update, %{ip: new_ip}, actor: actor)
             |> Ash.update()

    {:ok, group} =
      SweepGroup
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Sweep Changed IP #{unique_id}",
          partition: partition,
          agent_ids: [],
          static_targets: [old_ip]
        },
        actor: actor
      )
      |> Ash.create()

    assert {:ok, stats} =
             SweepResultsIngestor.ingest_results(
               [
                 %{
                   "host_ip" => old_ip,
                   "hostname" => "new-host-at-old-ip-#{unique_id}",
                   "available" => true
                 }
               ],
               Ash.UUID.generate(),
               actor: actor,
               sweep_group_id: group.id,
               agent_id: agent_id,
               authenticated_agent_id: agent_id,
               authenticated_partition_id: partition,
               config_version: "hash-changed-ip-#{unique_id}"
             )

    assert stats.devices_created == 1
    assert stats.devices_updated == 0

    assert {:ok, moved_page} =
             Device
             |> Ash.Query.filter(uid == ^device.uid)
             |> Ash.read(actor: actor)

    [moved_device] = results_from(moved_page)
    assert moved_device.ip == new_ip

    assert {:ok, old_ip_page} =
             Device
             |> Ash.Query.filter(ip == ^old_ip)
             |> Ash.read(actor: actor)

    [provisional] = results_from(old_ip_page)

    refute provisional.uid == device.uid
    assert provisional.metadata["identity_state"] == "provisional"
    assert provisional.metadata["identity_source"] == "sweep_ip_seed"
  end
end
