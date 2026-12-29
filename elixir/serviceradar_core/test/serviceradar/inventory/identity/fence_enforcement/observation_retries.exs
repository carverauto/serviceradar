defmodule ServiceRadar.Inventory.Identity.FenceEnforcementTest.ObservationRetries do
  @moduledoc false

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1]
  import ServiceRadar.Inventory.Identity.FenceEnforcementTest.Fixtures
  import ServiceRadar.Inventory.Identity.FenceEnforcementTest.Observations

  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceIdentifier
  alias ServiceRadar.Inventory.DeviceSourceObservationIngestor
  alias ServiceRadar.Inventory.Identity.MergeEngine
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport

  def unmerge(ctx) do
    %{actor: actor} = ctx
    original = seed!(ctx, "dso-armis-original")
    survivor = seed!(ctx, "dso-armis-survivor")
    source_instance = unique_source_instance("armis-unmerge")
    scoped_partition = "default:armis:#{source_instance}"
    armis_id = "armis-#{System.unique_integer([:positive, :monotonic])}"
    scoped_integration_id = "armis:#{source_instance}:device:#{armis_id}"

    on_exit(fn ->
      Repo.query!("DELETE FROM platform.device_revival_audit WHERE device_uid = $1", [
        original.uid
      ])

      cleanup_source_snapshot!(source_instance, "armis")
    end)

    {:ok, _} =
      DeviceIdentifier
      |> Ash.Changeset.for_create(:register, %{
        device_id: original.uid,
        identifier_type: :armis_device_id,
        identifier_value: armis_id,
        partition: scoped_partition,
        source: "armis"
      })
      |> Ash.create(actor: actor)

    {:ok, _} =
      DeviceIdentifier
      |> Ash.Changeset.for_create(:register, %{
        device_id: original.uid,
        identifier_type: :integration_id,
        identifier_value: scoped_integration_id,
        partition: scoped_partition,
        source: "armis"
      })
      |> Ash.create(actor: actor)

    assert :ok = merge!(original.uid, survivor.uid, actor)

    snapshot =
      dso_snapshot(
        source_instance,
        "armis-unmerge-1",
        "2",
        "2026-07-13T18:30:00.000000Z",
        "armis"
      )

    observation =
      dso_observation(
        snapshot,
        survivor.uid,
        armis_id,
        "armis:source:#{source_instance}:#{armis_id}"
      )

    Application.put_env(:serviceradar_core, :identity_fence_test_hooks, %{
      device_source_observation_after_pin:
        once_fun(fn -> assert :ok = MergeEngine.unmerge_device(original.uid, actor: actor) end)
    })

    assert :ok = DeviceSourceObservationIngestor.activate_resolved(snapshot, [observation])

    original_uid = original.uid
    survivor_uid = survivor.uid

    assert_receive {:fence, :stale,
                    %{pipeline: :device_source_observation_ingestor, device_id: ^survivor_uid}}

    refute_received {:fence, :abandoned, %{device_id: ^survivor_uid}}
    assert %Device{deleted_at: nil} = device!(original_uid, actor)
    assert %Device{deleted_at: nil} = device!(survivor_uid, actor)

    assert [%{device_id: ^original_uid, source_object_id: ^armis_id, present: true}] =
             dso_rows(source_instance, "armis")
  end

  def refresh_missing_and_merged(ctx) do
    %{actor: actor} = ctx
    purged_source = seed!(ctx, "dso-absent-source")
    purged_survivor = seed!(ctx, "dso-absent-survivor")
    merged_source = seed!(ctx, "dso-merged-source")
    merged_survivor = seed!(ctx, "dso-merged-survivor")
    source_instance = unique_source_instance("dso-absent-and-merged")
    on_exit(fn -> cleanup_source_snapshot!(source_instance) end)

    assert :ok = merge!(purged_source.uid, purged_survivor.uid, actor)
    assert :ok = merge!(merged_source.uid, merged_survivor.uid, actor)

    # Simulate a purged merge tombstone whose ocsf_devices row is gone while merge_audit remains.
    TestSupport.delete_device_fixtures!([purged_source.uid])

    snapshot =
      dso_snapshot(source_instance, "dso-combo-1", "3", "2026-07-13T18:35:00.000000Z")

    assert :ok =
             DeviceSourceObservationIngestor.activate_resolved(snapshot, [
               dso_observation(
                 snapshot,
                 purged_source.uid,
                 "obj-purged",
                 purged_source.integration_id
               ),
               dso_observation(
                 snapshot,
                 merged_source.uid,
                 "obj-merged",
                 merged_source.integration_id
               )
             ])

    purged_uid = purged_source.uid
    purged_survivor_uid = purged_survivor.uid
    merged_uid = merged_source.uid
    merged_survivor_uid = merged_survivor.uid

    assert_receive {:fence, :stale,
                    %{
                      pipeline: :device_source_observation_ingestor,
                      device_id: ^purged_uid,
                      pin: :absent
                    }}

    assert_receive {:fence, :stale,
                    %{
                      pipeline: :device_source_observation_ingestor,
                      device_id: ^merged_uid,
                      pin: :merged
                    }}

    refute_received {:fence, :abandoned, %{pipeline: :device_source_observation_ingestor}}

    by_obj =
      source_instance
      |> dso_rows()
      |> Map.new(fn row -> {row.source_object_id, row} end)

    assert %{device_id: ^purged_survivor_uid, present: true} = by_obj["obj-purged"]
    assert %{device_id: ^merged_survivor_uid, present: true} = by_obj["obj-merged"]

    assert %{collection_id: "dso-combo-1", device_count: 2, absent_count: 0} =
             dso_snapshot_row(source_instance)
  end

  def preserve_sibling_pins(ctx) do
    %{actor: actor} = ctx
    stale_source = seed!(ctx, "dso-sibling-stale-src")
    stale_survivor = seed!(ctx, "dso-sibling-stale-surv")
    sibling_original = seed!(ctx, "dso-sibling-orig")
    sibling_survivor = seed!(ctx, "dso-sibling-surv")
    source_instance = unique_source_instance("dso-sibling-retry")

    on_exit(fn ->
      Repo.query!("DELETE FROM platform.device_revival_audit WHERE device_uid = $1", [
        sibling_original.uid
      ])

      cleanup_source_snapshot!(source_instance)
    end)

    assert :ok = merge!(stale_source.uid, stale_survivor.uid, actor)
    assert :ok = merge!(sibling_original.uid, sibling_survivor.uid, actor)

    snapshot =
      dso_snapshot(source_instance, "dso-sibling-1", "4", "2026-07-13T18:40:00.000000Z")

    # Attempt 1 catches stale_source (:merged) while sibling_survivor is pinned live.
    # Before attempt 2 locks, sibling_original unmerges from sibling_survivor; because
    # attempt 2 preserves sibling_survivor's original pin, the snapshot abandons instead
    # of committing the sibling observation to the wrong live device.
    calls = :atomics.new(1, [])

    Application.put_env(:serviceradar_core, :identity_fence_test_hooks, %{
      device_source_observation_after_pin: fn ->
        if :atomics.add_get(calls, 1, 1) == 2 do
          assert :ok = MergeEngine.unmerge_device(sibling_original.uid, actor: actor)
        end
      end
    })

    assert {:error, :identity_fence_stale} =
             DeviceSourceObservationIngestor.activate_resolved(snapshot, [
               dso_observation(
                 snapshot,
                 stale_source.uid,
                 "obj-stale",
                 stale_source.integration_id
               ),
               dso_observation(
                 snapshot,
                 sibling_survivor.uid,
                 "obj-sibling",
                 sibling_original.integration_id
               )
             ])

    stale_uid = stale_source.uid
    sibling_survivor_uid = sibling_survivor.uid

    assert_receive {:fence, :stale,
                    %{pipeline: :device_source_observation_ingestor, device_id: ^stale_uid}}

    assert_receive {:fence, :stale,
                    %{
                      pipeline: :device_source_observation_ingestor,
                      device_id: ^sibling_survivor_uid
                    }}

    assert_receive {:fence, :abandoned,
                    %{
                      pipeline: :device_source_observation_ingestor,
                      device_id: ^sibling_survivor_uid
                    }}

    assert dso_rows(source_instance) == []
    assert dso_snapshot_row(source_instance) == nil
  end

  def snapshot_refusals(ctx) do
    device = seed!(ctx, "dso-refusal")
    source_instance = unique_source_instance("dso-refusal")

    on_exit(fn -> cleanup_source_snapshot!(source_instance) end)

    snapshot =
      dso_snapshot(source_instance, "dso-ref-1", "5", "2026-07-13T18:45:00.000000Z")

    assert :ok =
             DeviceSourceObservationIngestor.activate_resolved(snapshot, [
               dso_observation(snapshot, device.uid, "obj-ref", device.integration_id)
             ])

    mismatch = %{snapshot | content_hash: String.duplicate("6", 64)}

    assert {:error, :collection_content_mismatch} =
             DeviceSourceObservationIngestor.activate_resolved(mismatch, [
               dso_observation(mismatch, device.uid, "obj-ref", device.integration_id)
             ])

    stale =
      dso_snapshot(source_instance, "dso-ref-0", "7", "2026-07-13T18:40:00.000000Z")

    assert {:error, :stale_source_snapshot} =
             DeviceSourceObservationIngestor.activate_resolved(stale, [
               dso_observation(stale, device.uid, "obj-ref", device.integration_id)
             ])

    assert [%{collection_id: "dso-ref-1", present: true}] = dso_rows(source_instance)
  end

  def unmerge_before_pinning(ctx) do
    %{actor: actor} = ctx
    original = seed!(ctx, "dso-prepin-orig")
    survivor = seed!(ctx, "dso-prepin-surv")
    source_instance = unique_source_instance("armis-prepin-unmerge")
    scoped_partition = "default:armis:#{source_instance}"
    armis_id = "armis-#{System.unique_integer([:positive, :monotonic])}"
    scoped_integration_id = "armis:#{source_instance}:device:#{armis_id}"

    on_exit(fn ->
      Repo.query!("DELETE FROM platform.device_revival_audit WHERE device_uid = $1", [
        original.uid
      ])

      cleanup_source_snapshot!(source_instance, "armis")
    end)

    {:ok, _} =
      DeviceIdentifier
      |> Ash.Changeset.for_create(:register, %{
        device_id: original.uid,
        identifier_type: :armis_device_id,
        identifier_value: armis_id,
        partition: scoped_partition,
        source: "armis"
      })
      |> Ash.create(actor: actor)

    {:ok, _} =
      DeviceIdentifier
      |> Ash.Changeset.for_create(:register, %{
        device_id: original.uid,
        identifier_type: :integration_id,
        identifier_value: scoped_integration_id,
        partition: scoped_partition,
        source: "armis"
      })
      |> Ash.create(actor: actor)

    assert :ok = merge!(original.uid, survivor.uid, actor)
    assert :ok = MergeEngine.unmerge_device(original.uid, actor: actor)

    snapshot =
      dso_snapshot(
        source_instance,
        "armis-prepin-1",
        "8",
        "2026-07-13T18:50:00.000000Z",
        "armis"
      )

    # Caller resolved survivor before unmerge finished, so attempt 1 pins survivor's live revision.
    observation =
      dso_observation(
        snapshot,
        survivor.uid,
        armis_id,
        "armis:source:#{source_instance}:#{armis_id}"
      )

    assert :ok = DeviceSourceObservationIngestor.activate_resolved(snapshot, [observation])

    original_uid = original.uid
    survivor_uid = survivor.uid

    assert_receive {:fence, :stale,
                    %{
                      pipeline: :device_source_observation_ingestor,
                      device_id: ^survivor_uid,
                      reason: :redirect_target
                    }}

    refute_received {:fence, :abandoned, %{device_id: ^survivor_uid}}

    assert [%{device_id: ^original_uid, source_object_id: ^armis_id, present: true}] =
             dso_rows(source_instance, "armis")
  end
end
