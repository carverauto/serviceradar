defmodule ServiceRadar.SweepJobs.SweepResultsSeedLifecycleE2ETest do
  use ServiceRadar.DataCase, async: false

  import ServiceRadar.TestSupport.SweepResultsFixtures

  alias ExUnit.CaptureLog
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.FleetIdentity
  alias ServiceRadar.Inventory.Identity.Ids
  alias ServiceRadar.Inventory.Identity.MergeEngine
  alias ServiceRadar.Inventory.IdentityReconciler
  alias ServiceRadar.Inventory.MergeAudit
  alias ServiceRadar.Repo

  @moduletag :integration

  setup_all :start_sweep_core
  setup :sweep_context

  # add-source-id-succession task 9.7: a seed is named by its address, so once a seed merged into
  # a survivor is purged, a sweep of its address derives the merged-away uid again. Creating it
  # would take the uid out of the redirect to its survivor. The sweep seeds the host under the
  # next uid of the chain instead, and again when that seed is merged away and purged in turn.
  test "a sweep never re-creates a purged merged-away seed", %{actor: actor, agent_id: agent_id} do
    unique_id = Ash.UUID.generate()
    ip = unique_ip("purged-seed-#{unique_id}")
    group = seed_sweep_group!(actor, "Sweep Purged Seed #{unique_id}", ip)

    first = sweep_seed!(actor, group, agent_id, ip)
    assert first.uid == address_seed_uid(ip)
    first_survivor = merge_survivor!(actor, "purged-seed-a-#{unique_id}")
    merge_and_purge!(actor, first.uid, first_survivor.uid)

    second = sweep_seed!(actor, group, agent_id, ip)
    assert second.uid == Ids.reseeded_device_id(first.uid)

    assert IdentityReconciler.resolve_canonical_device_id(first.uid, actor) ==
             {:ok, first_survivor.uid}

    second_survivor = merge_survivor!(actor, "purged-seed-b-#{unique_id}")
    merge_and_purge!(actor, second.uid, second_survivor.uid)

    third = sweep_seed!(actor, group, agent_id, ip)
    assert third.uid == Ids.reseeded_device_id(second.uid)

    assert IdentityReconciler.resolve_canonical_device_id(first.uid, actor) ==
             {:ok, first_survivor.uid}

    assert IdentityReconciler.resolve_canonical_device_id(second.uid, actor) ==
             {:ok, second_survivor.uid}
  end

  test "a sweep starts a fresh identity after payload retention of an unmerged seed", %{
    actor: actor,
    agent_id: agent_id
  } do
    unique_id = Ash.UUID.generate()
    ip = unique_ip("unmerged-seed-#{unique_id}")
    group = seed_sweep_group!(actor, "Sweep Unmerged Seed #{unique_id}", ip)

    seed = sweep_seed!(actor, group, agent_id, ip)
    ordinal = FleetIdentity.device_ordinal(seed.uid)
    survivor = merge_survivor!(actor, "unmerged-seed-#{unique_id}")

    assert :ok =
             MergeEngine.merge_devices(seed.uid, survivor.uid,
               actor: actor,
               reason: "identity_resolution"
             )

    assert :ok = MergeEngine.unmerge_device(seed.uid, actor: actor)

    assert {:ok, _deleted} =
             actor
             |> reload_device!(seed.uid)
             |> Ash.Changeset.for_update(
               :soft_delete,
               %{deleted_reason: "test", deleted_by: "sweep_results_flow_e2e"},
               actor: actor
             )
             |> Ash.update()

    purge!(seed.uid)

    assert sweep_seed!(actor, group, agent_id, ip).uid == Ids.reseeded_device_id(seed.uid)
    assert IdentityReconciler.resolve_canonical_device_id(seed.uid, actor) == {:ok, seed.uid}

    assert %{rows: [[^ordinal, true, "test", %NaiveDateTime{}]]} =
             Repo.query!(
               "SELECT o.ordinal, o.tombstoned, d.deleted_reason, d.identity_purged_at " <>
                 "FROM platform.device_fleet_ordinals o JOIN platform.ocsf_devices d USING(uid) WHERE uid = $1",
               [seed.uid]
             )
  end

  test "released seeds stay retired while a fresh address identity can start after payload retention",
       %{
         actor: actor,
         agent_id: agent_id
       } do
    ip = "192.0.2.74"
    group = seed_sweep_group!(actor, "Released seed #{Ash.UUID.generate()}", ip)
    seed = sweep_seed!(actor, group, agent_id, ip)
    ordinal = FleetIdentity.device_ordinal(seed.uid)

    assert {:ok, _} =
             Device.soft_delete(seed, "seed_released", "system:seed_release", actor: actor)

    Repo.query!("UPDATE platform.ocsf_devices SET ip = NULL WHERE uid = $1", [seed.uid])

    assert {:ok, %{devices_created: 0}} = ingest_seed(actor, group, agent_id, ip)
    assert devices_at(actor, ip) == []
    assert include_deleted_device!(actor, seed.uid).deleted_reason == "seed_released"

    purge!(seed.uid)
    retained = row_state(actor, seed.uid)
    successor = sweep_seed!(actor, group, agent_id, ip)

    assert successor.uid == Ids.reseeded_device_id(seed.uid)
    assert FleetIdentity.device_ordinal(successor.uid) != ordinal
    assert {:ok, %{devices_created: 0}} = ingest_seed(actor, group, agent_id, ip)
    assert [current] = devices_at(actor, ip)
    assert current.uid == successor.uid

    assert Map.drop(row_state(actor, seed.uid), [:metadata, :identity_revision, :version]) ==
             Map.drop(retained, [:metadata, :identity_revision, :version])

    assert include_deleted_device!(actor, seed.uid).metadata["_seed_successor"] == successor.uid
    assert include_deleted_device!(actor, seed.uid).deleted_reason == "seed_released"

    assert %{rows: [[^ordinal, true]]} =
             Repo.query!(
               "SELECT ordinal, tombstoned FROM platform.device_fleet_ordinals WHERE uid = $1",
               [seed.uid]
             )

    assert revival_audit_rows(seed.uid) == []

    # A source-retired successor keeps its separate guarded-return policy even after purge.
    assert {:ok, _} =
             Device.soft_delete(current, "source_retired", "system:source_retirement",
               actor: actor
             )

    purge!(current.uid)
    source_retired = row_state(actor, current.uid)
    assert {:ok, %{devices_created: 0}} = ingest_seed(actor, group, agent_id, ip)
    assert devices_at(actor, ip) == []
    assert row_state(actor, current.uid) == source_retired
    assert revival_audit_rows(current.uid) == []
  end

  # The chain is bounded (@max_seed_uid_attempts): a host whose every uid within the bound
  # redirects is left unseeded, and the sweep logs it. The merge rows are written directly,
  # as the purge of every seed of such a chain would leave them.
  test "a sweep leaves a host unseeded when every uid of its chain redirects", %{
    actor: actor,
    agent_id: agent_id
  } do
    unique_id = Ash.UUID.generate()
    ip = unique_ip("redirected-chain-#{unique_id}")
    group = seed_sweep_group!(actor, "Sweep Redirected Chain #{unique_id}", ip)
    survivor = merge_survivor!(actor, "redirected-chain-#{unique_id}")
    chain = ip |> address_seed_uid() |> Stream.iterate(&Ids.reseeded_device_id/1) |> Enum.take(9)

    for uid <- Enum.take(chain, 8), do: record_merge!(actor, uid, survivor.uid)

    log =
      CaptureLog.capture_log(fn ->
        assert {:ok, stats} = ingest_seed(actor, group, agent_id, ip)
        assert stats.devices_created == 0
      end)

    assert log =~ "No free seed uid for #{ip} within 8 uids, the last #{Enum.at(chain, 7)} "
    assert devices_with_uids(actor, chain) == []
  end

  # A uid whose redirect cannot be followed is not seeded either: an unanswered resolution is
  # never read as a free uid. The merge rows form a cycle, which MergeEngine never writes, so
  # the resolver runs out of depth.
  test "a sweep leaves a host unseeded when its uid cannot be resolved", %{
    actor: actor,
    agent_id: agent_id
  } do
    unique_id = Ash.UUID.generate()
    ip = unique_ip("unresolved-seed-#{unique_id}")
    group = seed_sweep_group!(actor, "Sweep Unresolved Seed #{unique_id}", ip)
    uid = address_seed_uid(ip)
    other = "sr:" <> Ash.UUID.generate()

    record_merge!(actor, uid, other)
    record_merge!(actor, other, uid)

    log =
      CaptureLog.capture_log(fn ->
        assert {:ok, stats} = ingest_seed(actor, group, agent_id, ip)
        assert stats.devices_created == 0
      end)

    assert log =~ "Could not resolve seed uid #{uid} for #{ip}"
    assert devices_with_uids(actor, [uid, Ids.reseeded_device_id(uid)]) == []
  end

  test "a sweep keeps creating new identities after more than eight purge cycles for a released seed",
       %{
         actor: actor,
         agent_id: agent_id
       } do
    assert_seed_succession(actor, agent_id, "seed_released")
  end

  test "a sweep keeps creating new identities after more than eight purge cycles for a merged seed",
       %{
         actor: actor,
         agent_id: agent_id
       } do
    assert_seed_succession(actor, agent_id, "merged")
  end

  test "a sweep stores progress when one attempt examines eight reserved uids", %{
    actor: actor,
    agent_id: agent_id
  } do
    ip = unique_ip("deferred-seed-#{Ash.UUID.generate()}")
    group = seed_sweep_group!(actor, "Sweep Deferred Seed #{Ash.UUID.generate()}", ip)
    seed = sweep_seed!(actor, group, agent_id, ip)
    root = seed.uid
    retire_and_purge!(actor, seed)

    last =
      Enum.reduce(1..8, root, fn _cycle, previous ->
        created = sweep_seed!(actor, group, agent_id, ip)
        assert created.uid == Ids.reseeded_device_id(previous)
        retire_and_purge!(actor, created)
        created.uid
      end)

    # Simulate a retained chain from before durable heads were introduced.
    Repo.query!(
      "UPDATE platform.ocsf_devices SET metadata = metadata - '_seed_successor', identity_revision = identity_revision + 1 WHERE uid = $1",
      [root]
    )

    revision = identity_revision!(root)
    chain = root |> Stream.iterate(&Ids.reseeded_device_id/1) |> Enum.take(9)

    log =
      CaptureLog.capture_log(fn ->
        assert {:ok, %{devices_created: 0}} = ingest_seed(actor, group, agent_id, ip)
      end)

    assert log =~ "No free seed uid for #{ip} within 8 uids, the last #{Enum.at(chain, 7)} "
    assert include_deleted_device!(actor, root).metadata["_seed_successor"] == last
    assert identity_revision!(root) > revision
    assert sweep_seed!(actor, group, agent_id, ip).uid == Ids.reseeded_device_id(last)
  end

  defp assert_seed_succession(actor, agent_id, root_reason) do
    ip = unique_ip("long-seed-#{Ash.UUID.generate()}")
    group = seed_sweep_group!(actor, "Sweep Long Seed #{Ash.UUID.generate()}", ip)
    seed = sweep_seed!(actor, group, agent_id, ip)
    root = seed.uid
    root_ordinal = FleetIdentity.device_ordinal(root)

    merged_into =
      if root_reason == "merged" do
        survivor = merge_survivor!(actor, "long-seed-#{Ash.UUID.generate()}")
        assert :ok = IdentityReconciler.merge_devices(root, survivor.uid, actor: actor)
        purge!(root)
        survivor.uid
      else
        retire_and_purge!(actor, seed)
        nil
      end

    root_revision = identity_revision!(root)

    {current, ordinals} =
      Enum.reduce(1..9, {root, [root_ordinal]}, fn _cycle, {previous, ordinals} ->
        created = sweep_seed!(actor, group, agent_id, ip)
        assert created.uid == Ids.reseeded_device_id(previous)
        ordinal = FleetIdentity.device_ordinal(created.uid)
        refute ordinal in ordinals
        retire_and_purge!(actor, created)
        {created.uid, [ordinal | ordinals]}
      end)

    successor = sweep_seed!(actor, group, agent_id, ip)
    assert successor.uid == Ids.reseeded_device_id(current)
    refute FleetIdentity.device_ordinal(successor.uid) in ordinals
    root_row = include_deleted_device!(actor, root)
    assert root_row.metadata["_seed_successor"] == successor.uid
    assert root_row.identity_purged_at
    assert root_row.deleted_reason == root_reason
    assert identity_revision!(root) > root_revision

    assert %{rows: [[^root_ordinal, true]]} =
             Repo.query!(
               "SELECT ordinal, tombstoned FROM platform.device_fleet_ordinals WHERE uid = $1",
               [root]
             )

    assert revival_audit_rows(root) == []

    if merged_into do
      assert {:ok, ^merged_into} = IdentityReconciler.resolve_canonical_device_id(root, actor)
    end
  end

  defp merge_survivor!(actor, suffix) do
    assert {:ok, survivor} =
             Device
             |> Ash.Changeset.for_create(
               :create,
               %{
                 uid: "device-survivor-#{suffix}",
                 ip: unique_ip("survivor-#{suffix}"),
                 hostname: "survivor-#{suffix}",
                 discovery_sources: ["armis"],
                 is_available: true
               },
               actor: actor
             )
             |> Ash.create()

    survivor
  end

  defp merge_and_purge!(actor, from_uid, to_uid) do
    assert :ok =
             MergeEngine.merge_devices(from_uid, to_uid,
               actor: actor,
               reason: "identity_resolution"
             )

    assert include_deleted_device!(actor, from_uid).deleted_reason == "merged"
    purge!(from_uid)
  end

  defp record_merge!(actor, from_uid, to_uid) do
    assert {:ok, _merge} =
             MergeAudit.record(
               %{
                 from_device_id: from_uid,
                 to_device_id: to_uid,
                 reason: "identity_resolution",
                 source: "sweep_results_flow_e2e"
               },
               actor: actor
             )
  end
end
