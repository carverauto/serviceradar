defmodule ServiceRadar.SweepJobs.SweepResultsTombstonesE2ETest do
  use ServiceRadar.DataCase, async: false

  import ServiceRadar.TestSupport.SweepResultsFixtures

  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.EphemeralDeviceExpiry
  alias ServiceRadar.Repo
  alias ServiceRadar.SweepJobs.SweepGroup
  alias ServiceRadar.SweepJobs.SweepResultsIngestor

  require Ash.Query

  @moduletag :integration

  setup_all :start_sweep_core
  setup :sweep_context

  # #4617: the IP lookup falls back to a tombstone, so a sweep of a merged-away device's old
  # address reaches it; the sweep must leave it deleted and record the skip, and
  # (add-source-id-succession D12) write nothing to it.
  test "ingest results never restores a merged-away device resolved by IP", %{
    actor: actor,
    agent_id: agent_id
  } do
    unique_id = Ash.UUID.generate()
    ip = unique_ip("merged-deleted-#{unique_id}")
    partition = "default"

    {:ok, device} =
      Device
      |> Ash.Changeset.for_create(
        :create,
        %{
          uid: "device-merged-deleted-#{unique_id}",
          ip: ip,
          hostname: "merged-#{unique_id}",
          discovery_sources: ["armis"],
          is_available: false
        },
        actor: actor
      )
      |> Ash.create()

    assert {:ok, tombstone} =
             device
             |> Ash.Changeset.for_update(
               :soft_delete,
               %{deleted_reason: "merged", deleted_by: "sweep_results_flow_e2e"},
               actor: actor
             )
             |> Ash.update()

    {:ok, group} =
      SweepGroup
      |> Ash.Changeset.for_create(
        :create,
        %{name: "Sweep Merged Deleted #{unique_id}", partition: partition, agent_ids: []},
        actor: actor
      )
      |> Ash.create()

    handler_id = "merged-restore-skipped-#{unique_id}"
    test_pid = self()

    :ok =
      :telemetry.attach(
        handler_id,
        [:serviceradar, :sweep, :restore, :merged_skipped],
        fn _event, measurements, metadata, _config ->
          send(test_pid, {:merged_restore_skipped, measurements, metadata})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    before_sweep = row_state(actor, device.uid)

    assert {:ok, _stats} =
             SweepResultsIngestor.ingest_results(
               [%{"host_ip" => ip, "hostname" => "revived-#{unique_id}", "available" => true}],
               Ash.UUID.generate(),
               actor: actor,
               sweep_group_id: group.id,
               agent_id: agent_id,
               authenticated_agent_id: agent_id,
               authenticated_partition_id: partition,
               config_version: "hash-merged-deleted-#{unique_id}"
             )

    uid = device.uid
    assert_receive {:merged_restore_skipped, %{count: 1}, %{device_uids: [^uid]}}

    assert {:ok, page} =
             Device
             |> Ash.Query.for_read(:read, %{include_deleted: true})
             |> Ash.Query.filter(uid == ^device.uid)
             |> Ash.read(actor: actor)

    [after_sweep] = results_from(page)

    assert after_sweep.deleted_at == tombstone.deleted_at
    assert after_sweep.deleted_reason == "merged"
    assert after_sweep.identity_revision == tombstone.identity_revision
    assert row_state(actor, device.uid) == before_sweep
  end

  # Nor a retained tombstone (Device.retained_reasons/0), which only an operator restore or the
  # return of a retired source id revives. The grace pass releases the address of a record it
  # deletes, so each tombstone here is soft-deleted directly with its address kept: the
  # sweep's refusal must not rest on that release. Nor does it write to one (D12).
  test "ingest results never restores a retained tombstone resolved by IP", %{
    actor: actor,
    agent_id: agent_id
  } do
    for reason <- Device.retained_reasons() do
      unique_id = Ash.UUID.generate()
      ip = unique_ip("retained-deleted-#{unique_id}")
      partition = "default"

      {:ok, device} =
        Device
        |> Ash.Changeset.for_create(
          :create,
          %{
            uid: "device-retained-deleted-#{unique_id}",
            ip: ip,
            hostname: "retained-#{unique_id}",
            discovery_sources: ["armis"],
            is_available: false
          },
          actor: actor
        )
        |> Ash.create()

      assert {:ok, tombstone} =
               device
               |> Ash.Changeset.for_update(
                 :soft_delete,
                 %{deleted_reason: reason, deleted_by: "sweep_results_flow_e2e"},
                 actor: actor
               )
               |> Ash.update()

      {:ok, group} =
        SweepGroup
        |> Ash.Changeset.for_create(
          :create,
          %{name: "Sweep Retained Deleted #{unique_id}", partition: partition, agent_ids: []},
          actor: actor
        )
        |> Ash.create()

      handler_id = "retained-restore-skipped-#{unique_id}"
      test_pid = self()

      :ok =
        :telemetry.attach(
          handler_id,
          [:serviceradar, :sweep, :restore, :retained_skipped],
          fn _event, measurements, metadata, _config ->
            send(test_pid, {:retained_restore_skipped, measurements, metadata})
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      before_sweep = row_state(actor, device.uid)

      assert {:ok, _stats} =
               SweepResultsIngestor.ingest_results(
                 [%{"host_ip" => ip, "hostname" => "revived-#{unique_id}", "available" => true}],
                 Ash.UUID.generate(),
                 actor: actor,
                 sweep_group_id: group.id,
                 agent_id: agent_id,
                 authenticated_agent_id: agent_id,
                 authenticated_partition_id: partition,
                 config_version: "hash-retained-deleted-#{unique_id}"
               )

      uid = device.uid
      assert_receive {:retained_restore_skipped, %{count: 1}, %{device_uids: [^uid]}}

      after_sweep = include_deleted_device!(actor, uid)
      assert after_sweep.deleted_at == tombstone.deleted_at
      assert after_sweep.deleted_reason == reason
      assert after_sweep.identity_revision == tombstone.identity_revision
      assert row_state(actor, uid) == before_sweep
    end
  end

  # add-source-id-succession D12: expiry judged the device gone, and an answer on its address
  # disproves that, so the sweep restores it whatever its discovery sources. The restore runs
  # through :restore, which bumps the revision and leaves a revival audit row, and before the
  # sighting is written, so the restored record takes it.
  test "a sweep restores an expired sweep-only device that answers", %{
    actor: actor,
    agent_id: agent_id
  } do
    unique_id = Ash.UUID.generate()
    ip = unique_ip("expired-returns-#{unique_id}")
    group = seed_sweep_group!(actor, "Sweep Expired Returns #{unique_id}", ip)
    expired = expired_device!(actor, "returns-#{unique_id}", ip, ["sweep"])

    assert {:ok, stats} = ingest_report(actor, group.id, agent_id, available_result(ip))
    assert stats.devices_created == 0

    restored = include_deleted_device!(actor, expired.uid)
    assert is_nil(restored.deleted_at)
    assert is_nil(restored.deleted_by)
    assert is_nil(restored.deleted_reason)
    assert restored.identity_revision == expired.identity_revision + 1
    assert restored.discovery_sources == ["sweep"]
    assert restored.is_available
    assert restored.metadata["sweep_last_available_at"]

    assert revival_audit_rows(expired.uid) == [
             ["system:ephemeral_device_expiry", EphemeralDeviceExpiry.deleted_reason()]
           ]

    assert [%{uid: uid}] = devices_at(actor, ip)
    assert uid == expired.uid
  end

  # Only an answer disproves expiry: a sweep that finds the address down leaves the device
  # deleted, whatever its sources, and writes nothing to it, the hysteresis count included.
  test "a sweep that finds an expired device down leaves it deleted and unchanged", %{
    actor: actor,
    agent_id: agent_id
  } do
    for sources <- [["sweep"], ["mapper"]] do
      unique_id = Ash.UUID.generate()
      ip = unique_ip("expired-down-#{unique_id}")
      group = seed_sweep_group!(actor, "Sweep Expired Down #{unique_id}", ip)
      expired = expired_device!(actor, "down-#{unique_id}", ip, sources)
      before_sweep = row_state(actor, expired.uid)

      assert {:ok, stats} = ingest_report(actor, group.id, agent_id, unavailable_result(ip))
      assert stats.devices_created == 0

      assert row_state(actor, expired.uid) == before_sweep,
             "a down report changed an expired device with sources #{inspect(sources)}"

      assert revival_audit_rows(expired.uid) == []
    end
  end

  # A sweep-only device an operator deleted stays deleted, as before D12: a sweep is evidence,
  # and evidence reviving an operator's deletion is the failure the tombstone rule records. The
  # sweep's sighting, either way, does not land on the tombstone.
  test "a sweep leaves an operator-deleted sweep-only device deleted and unchanged", %{
    actor: actor,
    agent_id: agent_id
  } do
    unique_id = Ash.UUID.generate()
    ip = unique_ip("operator-deleted-#{unique_id}")
    group = seed_sweep_group!(actor, "Sweep Operator Deleted #{unique_id}", ip)

    assert {:ok, device} =
             Device
             |> Ash.Changeset.for_create(
               :create,
               %{
                 uid: "device-operator-deleted-#{unique_id}",
                 ip: ip,
                 hostname: "operator-deleted-#{unique_id}",
                 discovery_sources: ["sweep"],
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

    before_sweep = row_state(actor, device.uid)

    for result <- [available_result(ip), unavailable_result(ip)] do
      assert {:ok, stats} = ingest_report(actor, group.id, agent_id, result)
      assert stats.devices_created == 0

      assert row_state(actor, device.uid) == before_sweep,
             "a sweep reporting #{inspect(result["available"])} changed the tombstone"
    end

    assert revival_audit_rows(device.uid) == []
  end

  # Another discovery source lets a sweep bring an operator-deleted device back, but only when
  # its address answers. A sweep that keeps covering the address of a device that is gone must
  # not undo the deletion.
  test "a sweep that finds an operator-deleted non-sweep device down leaves it deleted", %{
    actor: actor,
    agent_id: agent_id
  } do
    unique_id = Ash.UUID.generate()
    ip = unique_ip("operator-deleted-down-#{unique_id}")
    group = seed_sweep_group!(actor, "Sweep Operator Deleted Down #{unique_id}", ip)

    assert {:ok, device} =
             Device
             |> Ash.Changeset.for_create(
               :create,
               %{
                 uid: "device-operator-deleted-down-#{unique_id}",
                 ip: ip,
                 hostname: "operator-deleted-down-#{unique_id}",
                 discovery_sources: ["camera_plugin", "sweep"],
                 is_available: true
               },
               actor: actor
             )
             |> Ash.create()

    assert {:ok, _deleted} =
             device
             |> Ash.Changeset.for_update(
               :soft_delete,
               %{deleted_reason: "ui_delete", deleted_by: "sweep_results_flow_e2e"},
               actor: actor
             )
             |> Ash.update()

    before_sweep = row_state(actor, device.uid)

    assert {:ok, stats} = ingest_report(actor, group.id, agent_id, unavailable_result(ip))
    assert stats.devices_created == 0
    assert row_state(actor, device.uid) == before_sweep
    assert revival_audit_rows(device.uid) == []
  end

  # A marked record (`source_retired_at`) stays live until the grace pass deletes it, and a
  # sweep may keep finding it there. That is evidence: it neither clears the mark nor counts
  # as an identity-bearing observation.
  test "a sweep that keeps answering a marked record leaves the mark", %{
    actor: actor,
    agent_id: agent_id
  } do
    unique_id = Ash.UUID.generate()
    ip = unique_ip("marked-#{unique_id}")
    partition = "default"

    {:ok, device} =
      Device
      |> Ash.Changeset.for_create(
        :create,
        %{
          uid: "device-marked-#{unique_id}",
          ip: ip,
          hostname: "marked-#{unique_id}",
          discovery_sources: ["armis"],
          is_available: false
        },
        actor: actor
      )
      |> Ash.create()

    %{num_rows: 1} =
      Repo.query!(
        "UPDATE platform.ocsf_devices SET source_retired_at = now() - interval '1 day' WHERE uid = $1",
        [device.uid]
      )

    marked = include_deleted_device!(actor, device.uid)
    assert %DateTime{} = marked.source_retired_at

    {:ok, group} =
      SweepGroup
      |> Ash.Changeset.for_create(
        :create,
        %{name: "Sweep Marked #{unique_id}", partition: partition, agent_ids: []},
        actor: actor
      )
      |> Ash.create()

    assert {:ok, stats} =
             SweepResultsIngestor.ingest_results(
               [%{"host_ip" => ip, "hostname" => "marked-#{unique_id}", "available" => true}],
               Ash.UUID.generate(),
               actor: actor,
               sweep_group_id: group.id,
               agent_id: agent_id,
               authenticated_agent_id: agent_id,
               authenticated_partition_id: partition,
               config_version: "hash-marked-#{unique_id}"
             )

    # The sweep reached the marked record and refreshed it, rather than creating another.
    assert stats.devices_created == 0
    assert stats.devices_updated == 1

    after_sweep = include_deleted_device!(actor, device.uid)
    assert after_sweep.is_available
    assert after_sweep.deleted_at == nil
    assert after_sweep.source_retired_at == marked.source_retired_at
    assert after_sweep.metadata["identity_state"] == "source_retired"
    assert after_sweep.identity_observed_at == nil
  end

  # A device no source but `sources` found, last seen down, then expired by
  # EphemeralDeviceExpiry with a reference time past its window.
  defp expired_device!(actor, suffix, ip, sources) do
    assert {:ok, device} =
             Device
             |> Ash.Changeset.for_create(
               :create,
               %{
                 uid: "device-expired-#{suffix}",
                 ip: ip,
                 hostname: "expired-#{suffix}",
                 discovery_sources: sources,
                 is_available: false
               },
               actor: actor
             )
             |> Ash.create()

    settings = %{
      ephemeral_expiry_enabled: true,
      ephemeral_expiry_days: 1,
      ephemeral_expiry_max_fraction: 1.0,
      batch_size: 10
    }

    assert {:ok, %{expired: 1}} =
             EphemeralDeviceExpiry.run(settings, actor,
               uids: [device.uid],
               now: DateTime.shift(DateTime.utc_now(), day: 2)
             )

    expired = include_deleted_device!(actor, device.uid)
    assert expired.deleted_reason == EphemeralDeviceExpiry.deleted_reason()
    expired
  end
end
