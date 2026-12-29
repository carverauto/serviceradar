Code.require_file("fence_enforcement/fixtures.exs", __DIR__)
Code.require_file("fence_enforcement/observations.exs", __DIR__)
Code.require_file("fence_enforcement/observation_retries.exs", __DIR__)
Code.require_file("fence_enforcement/endpoint_inventory.exs", __DIR__)
Code.require_file("fence_enforcement/sweeps.exs", __DIR__)
Code.require_file("fence_enforcement/sweep_retries.exs", __DIR__)

defmodule ServiceRadar.Inventory.Identity.FenceEnforcementTest do
  @moduledoc """
  The identity fence enforced on the sync ingest path (#4618).

  `SyncIngestor` resolves a batch, pins the devices it resolved, and writes the
  device rows and identifiers in one transaction that locks those rows first. These
  tests put an identity transition between the pin and the write through the
  `:identity_fence_test_hooks` barriers, and check the write that follows: it must
  not land on the identity the batch resolved before the transition, it must be
  re-resolved and retried once, and a second transition abandons it with telemetry.

  Unboxed: the mutual-exclusion test needs a second transaction that really waits
  on the batch's row locks, which the shared sandbox cannot model.
  """

  use ServiceRadar.DataCase, async: false

  import ServiceRadar.Inventory.Identity.FenceEnforcementTest.Fixtures

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Edge.AgentGatewaySync
  alias ServiceRadar.Infrastructure.Agent, as: AgentRecord
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceIdentifier
  alias ServiceRadar.Inventory.Identity.FenceEnforcementTest.EndpointInventory
  alias ServiceRadar.Inventory.Identity.FenceEnforcementTest.ObservationRetries
  alias ServiceRadar.Inventory.Identity.FenceEnforcementTest.Observations
  alias ServiceRadar.Inventory.Identity.FenceEnforcementTest.SweepRetries
  alias ServiceRadar.Inventory.Identity.FenceEnforcementTest.Sweeps
  alias ServiceRadar.Inventory.Identity.Registrar
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport

  @moduletag :integration
  @moduletag sandbox: :unboxed

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    actor = SystemActor.system(:fence_enforcement_test)
    test_pid = self()
    handler_id = "fence-enforcement-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach_many(
        handler_id,
        [
          [:serviceradar, :identity_fence, :stale],
          [:serviceradar, :identity_fence, :abandoned],
          [:serviceradar, :identity_fence, :fallback],
          [:serviceradar, :identity_fence, :retained]
        ],
        fn event, _measurements, metadata, _config ->
          send(test_pid, {:fence, List.last(event), metadata})
        end,
        nil
      )

    on_exit(fn ->
      :telemetry.detach(handler_id)
      Application.delete_env(:serviceradar_core, :identity_fence_test_hooks)
      Application.delete_env(:serviceradar_core, :device_writes_test_hooks)
    end)

    {:ok, actor: actor}
  end

  test "a merge between pin and write moves the write to the survivor", ctx do
    %{actor: actor} = ctx
    source = seed!(ctx, "fence-merge-source")
    survivor = seed!(ctx, "fence-merge-survivor")
    new_mac = doc_mac()

    once(fn -> merge!(source.uid, survivor.uid, actor) end)

    assert :ok =
             ingest(actor, [update(source.integration_id, source.ip, "after-merge", new_mac)])

    # The stale write for the source was withheld and re-resolved: the source's
    # integration id now belongs to the survivor, so the write -- hostname and the
    # new MAC -- landed there, and the tombstone was left alone.
    source_uid = source.uid
    assert_receive {:fence, :stale, %{pipeline: :sync_ingestor, device_id: ^source_uid}}

    assert %Device{deleted_reason: "merged"} = device!(source.uid, actor)
    assert %Device{deleted_at: nil, hostname: "after-merge"} = device!(survivor.uid, actor)
    assert new_mac |> String.replace(":", "") |> String.upcase() |> owner(actor) == survivor.uid
    refute_received {:fence, :abandoned, %{device_id: ^source_uid}}
  end

  test "a merge and a purge between pin and write do not re-create the purged uid", ctx do
    %{actor: actor} = ctx
    source = seed!(ctx, "fence-purge-source")
    survivor = seed!(ctx, "fence-purge-survivor")

    once(fn ->
      merge!(source.uid, survivor.uid, actor)
      assert {_stats, 1} = purge!(source.uid)
    end)

    assert :ok = ingest(actor, [uid_update(source.uid, source.ip, "after-purge")])

    source_uid = source.uid

    assert {:ok, %Device{identity_purged_at: %DateTime{}, deleted_reason: "merged"} = tombstone} =
             Device.get_by_uid(source.uid, true, actor: actor)

    revision = tombstone.identity_revision
    assert_receive {:fence, :stale, %{device_id: ^source_uid, current_revision: ^revision}}

    # The re-resolved write landed on the survivor. Its hostname stays: NetBox is
    # a different source at the same tier as the one that recorded it.
    assert %Device{hostname: "fence-purge-survivor", discovery_sources: sources} =
             device!(survivor.uid, actor)

    assert "netbox" in sources
  end

  test "a second transition during the retried write abandons it with telemetry", ctx do
    %{actor: actor} = ctx
    device = seed!(ctx, "fence-storm")

    # Every attempt sees its device's identity move under it.
    hook(fn ->
      {:ok, current} = Device.get_by_uid(device.uid, false, actor: actor)
      {:ok, _} = Device.bump_identity_revision(current, actor: actor)
    end)

    assert :ok = ingest(actor, [update(device.integration_id, device.ip, "never-lands", nil)])

    uid = device.uid
    assert_receive {:fence, :stale, %{device_id: ^uid}}
    assert_receive {:fence, :abandoned, %{pipeline: :sync_ingestor, device_id: ^uid}}
    assert %Device{hostname: hostname} = device!(device.uid, actor)
    assert hostname != "never-lands"
  end

  test "a merge that starts while the write holds its locks waits for it", ctx do
    %{actor: actor} = ctx
    source = seed!(ctx, "fence-lock-source")
    survivor = seed!(ctx, "fence-lock-survivor")
    test_pid = self()

    Application.put_env(:serviceradar_core, :identity_fence_test_hooks, %{
      sync_ingestor_in_fenced_write: fn ->
        merge = Task.async(fn -> merge!(source.uid, survivor.uid, actor) end)
        # The merge updates the rows this write has locked, so it cannot finish
        # while the write's transaction is open.
        send(test_pid, {:merge_blocked, Task.yield(merge, 1_000) == nil})
        send(test_pid, {:merge_task, merge})
      end
    })

    assert :ok = ingest(actor, [update(source.integration_id, source.ip, "before-merge", nil)])

    assert_receive {:merge_blocked, true}
    assert_receive {:merge_task, merge}
    assert :ok = Task.await(merge, 30_000)

    # The write committed first, on the device it resolved; the merge then folded
    # that device into the survivor. Nothing was stale.
    source_uid = source.uid
    refute_received {:fence, :stale, %{device_id: ^source_uid}}

    assert %Device{deleted_reason: "merged", hostname: "before-merge"} =
             device!(source.uid, actor)

    assert owner(source.integration_id, actor) == survivor.uid
  end

  test "an agent check-in whose device is merged before its identity writes lands on the survivor",
       ctx do
    %{actor: actor} = ctx
    agent_id = "fence-agent-#{System.unique_integer([:positive])}"
    attrs = agent_attrs(agent_id, unique_ip())

    assert {:ok, agent_uid} = AgentGatewaySync.ensure_device_for_agent(agent_id, attrs)
    track_device(ctx, agent_uid)
    survivor = seed!(ctx, "fence-agent-survivor")

    Application.put_env(:serviceradar_core, :identity_fence_test_hooks, %{
      agent_gateway_sync_after_pin: once_fun(fn -> merge!(agent_uid, survivor.uid, actor) end)
    })

    # The merge moved the agent's identifier to the survivor, so the re-resolved
    # check-in writes there instead of onto the merged-away device.
    assert {:ok, landed} = AgentGatewaySync.ensure_device_for_agent(agent_id, attrs)
    assert landed == survivor.uid

    assert_receive {:fence, :stale, %{pipeline: :agent_gateway_sync, device_id: ^agent_uid}}
    assert %Device{deleted_reason: "merged"} = device!(agent_uid, actor)
    assert owner(agent_id, actor) == survivor.uid
  end

  test "an agent check-in whose fenced identity write fails still completes unfenced", ctx do
    %{actor: actor} = ctx
    agent_id = "fence-agent-fallback-#{System.unique_integer([:positive])}"
    attrs = agent_attrs(agent_id, unique_ip())

    assert {:ok, device_uid} = AgentGatewaySync.ensure_device_for_agent(agent_id, attrs)
    track_device(ctx, device_uid)

    # The agent row exists but is not linked yet.
    assert {:ok, _agent} =
             AgentRecord
             |> Ash.Changeset.for_create(
               :register_connected,
               %{uid: agent_id, name: agent_id, host: "192.0.2.1", port: 50_051},
               actor: actor
             )
             |> Ash.create()

    on_exit(fn -> Repo.query!("DELETE FROM platform.ocsf_agents WHERE uid = $1", [agent_id]) end)

    # An identifier write fails inside the fenced transaction: a duplicate of the
    # agent's own identifier row violates the unique index and aborts it.
    Application.put_env(:serviceradar_core, :identity_fence_test_hooks, %{
      agent_gateway_sync_in_fenced_write:
        once_fun(fn ->
          _ =
            DeviceIdentifier
            |> Ash.Changeset.for_create(:register, %{
              device_id: device_uid,
              identifier_type: :agent_id,
              identifier_value: agent_id,
              partition: "default",
              source: "test"
            })
            |> Ash.create(actor: actor)
        end)
    })

    # Before the fence these writes were best effort; the check-in still completes.
    assert {:ok, ^device_uid} = AgentGatewaySync.ensure_device_for_agent(agent_id, attrs)
    assert_receive {:fence, :fallback, %{pipeline: :agent_gateway_sync, device_id: ^device_uid}}

    assert {:ok, %AgentRecord{device_uid: ^device_uid}} =
             AgentRecord.get_by_uid(agent_id, actor: actor)

    assert owner(agent_id, actor) == device_uid
  end

  test "an agent check-in whose identifiers match two devices commits its writes, then merges",
       ctx do
    %{actor: actor} = ctx
    agent_id = "fence-agent-conflict-#{System.unique_integer([:positive])}"
    mac = doc_mac()
    # device_identifiers stores a MAC normalized: no separators, upper case.
    stored_mac = mac |> String.replace(":", "") |> String.upcase()
    attrs = agent_attrs(agent_id, unique_ip())

    assert {:ok, agent_uid} = AgentGatewaySync.ensure_device_for_agent(agent_id, attrs)
    track_device(ctx, agent_uid)

    # A second device already owns the MAC the agent host will report.
    mac_owner = "fence-mac-owner-#{System.unique_integer([:positive])}"
    assert :ok = ingest(actor, [update(mac_owner, unique_ip(), "mac-owner", mac)])
    other_uid = owner(stored_mac, actor)
    track_device(ctx, other_uid)
    assert other_uid != agent_uid

    assert {:ok, landed} =
             AgentGatewaySync.ensure_device_for_agent(agent_id, %{attrs | host_macs: [mac]})

    assert landed in [agent_uid, other_uid]
    loser = if landed == agent_uid, do: other_uid, else: agent_uid

    assert %Device{deleted_reason: "merged"} = device!(loser, actor)
    assert %Device{deleted_at: nil} = device!(landed, actor)
    assert owner(agent_id, actor) == landed
    assert owner(stored_mac, actor) == landed
  end

  test "identifier-conflict merges are returned deferred and run only on request", ctx do
    %{actor: actor} = ctx
    first = seed!(ctx, "fence-conflict-first")
    second = seed!(ctx, "fence-conflict-second")
    n = System.unique_integer([:positive])
    armis_id = "fence-armis-#{n}"
    netbox_id = "fence-netbox-#{n}"

    assert :ok = Registrar.register_identifiers(first.uid, %{armis_id: armis_id}, actor: actor)
    assert :ok = Registrar.register_identifiers(second.uid, %{netbox_id: netbox_id}, actor: actor)

    assert {:ok, [{:conflicts, canonical, device_ids, _matches}] = deferred} =
             Registrar.register_identifiers_deferring_merge(
               first.uid,
               %{armis_id: armis_id, netbox_id: netbox_id},
               actor: actor
             )

    assert Enum.sort(device_ids) == Enum.sort([first.uid, second.uid])
    loser = Enum.find(device_ids, &(&1 != canonical))
    assert %Device{deleted_at: nil} = device!(loser, actor)

    assert :ok = Registrar.run_deferred_merge(deferred, actor)

    assert %Device{deleted_reason: "merged"} = device!(loser, actor)
    assert owner(armis_id, actor) == canonical
    assert owner(netbox_id, actor) == canonical
  end

  # An active-IP holder the upsert adopts is chosen inside the fenced transaction, so
  # the fence never pinned it. It is locked before the write and must still be live.
  test "a write redirected to an adopted address holder soft-deleted meanwhile is re-resolved",
       ctx do
    %{actor: actor} = ctx
    holder = address_only_holder!(ctx)

    once_before_write(fn ->
      {:ok, device} = Device.get_by_uid(holder.uid, false, actor: actor)
      {:ok, _} = Device.soft_delete(device, "fence_test_delete", "fence-test", actor: actor)
    end)

    integration_id = "fence-remap-deleted-#{System.unique_integer([:positive])}"
    assert :ok = ingest(actor, [update(integration_id, holder.ip, "remap-writer", nil)])

    # The write was not landed on the deleted holder (reviving it); it was
    # re-resolved and landed on a device of its own.
    landed = owner(integration_id, actor)
    track_device(ctx, landed)

    assert landed != holder.uid
    assert %Device{deleted_reason: "fence_test_delete"} = device!(holder.uid, actor)
    assert %Device{deleted_at: nil, ip: ip} = device!(landed, actor)
    assert ip == holder.ip

    assert_receive {:fence, :stale,
                    %{pipeline: :sync_ingestor, reason: :redirect_target, device_id: ^landed}}
  end

  test "a write redirected to an adopted address holder merged meanwhile is re-resolved", ctx do
    %{actor: actor} = ctx
    holder = address_only_holder!(ctx)
    survivor = seed!(ctx, "fence-remap-survivor")

    once_before_write(fn -> assert :ok = merge!(holder.uid, survivor.uid, actor) end)

    integration_id = "fence-remap-merged-#{System.unique_integer([:positive])}"
    assert :ok = ingest(actor, [update(integration_id, holder.ip, "remap-writer", nil)])

    # Without the check the identifiers followed the holder's merge onto the survivor.
    landed = owner(integration_id, actor)
    track_device(ctx, landed)

    refute landed in [holder.uid, survivor.uid]
    assert %Device{deleted_reason: "merged"} = device!(holder.uid, actor)

    assert_receive {:fence, :stale,
                    %{pipeline: :sync_ingestor, reason: :redirect_target, device_id: ^landed}}
  end

  test "a source observation snapshot whose device merges between pin and write lands on the survivor atomically",
       ctx do
    Observations.merge_to_survivor(ctx)
  end

  test "a source observation snapshot abandons after two consecutive transitions without writing stale device_id",
       ctx do
    Observations.repeated_transition(ctx)
  end

  test "a source observation targeting an operator-deleted retained device does not attach or revive it",
       ctx do
    Observations.retained_identity(ctx)
  end

  test "normal live source observation snapshots activate cleanly via activate_resolved and ingest with zero fence events",
       ctx do
    Observations.activate_live(ctx)
  end

  test "an Armis source observation whose device unmerges between pin and write resolves back to the restored owner",
       ctx do
    ObservationRetries.unmerge(ctx)
  end

  test "a source observation snapshot with both absent and merged pins re-resolves both in one retry",
       ctx do
    ObservationRetries.refresh_missing_and_merged(ctx)
  end

  test "a retry preserves unchanged sibling pins and abandons when a sibling unmerges before the retry locks",
       ctx do
    ObservationRetries.preserve_sibling_pins(ctx)
  end

  test "stale and mismatched snapshot refusals are returned verbatim outside the Ash transaction",
       ctx do
    ObservationRetries.snapshot_refusals(ctx)
  end

  test "attempt-1 ownership verification catches an Armis unmerge that finished before pinning",
       ctx do
    ObservationRetries.unmerge_before_pinning(ctx)
  end

  @tag sandbox: :boxed
  test "an endpoint inventory scan whose device is merged before write lands on the survivor",
       ctx do
    EndpointInventory.merge_before_write(ctx)
  end

  @tag sandbox: :boxed
  test "a second transition during endpoint inventory retry abandons the write", ctx do
    EndpointInventory.repeated_transition(ctx)
  end

  test "a sweep merge between pin and availability upsert withholds the stale source and writes the survivor",
       ctx do
    Sweeps.merge_before_upsert(ctx)
  end

  test "a sweep merge between availability upsert and fenced write withholds the stale source and writes the survivor",
       ctx do
    Sweeps.merge_after_upsert(ctx)
  end

  test "a failed probe whose device transitions between availability upsert and fenced write is counted once",
       ctx do
    Sweeps.failed_probe_transition(ctx)
  end

  test "a sweep whose pinned device undergoes two identity transitions is abandoned with telemetry",
       ctx do
    Sweeps.repeated_transition(ctx)
  end

  test "a sweep restoring an eligible soft-deleted device does not trip its own identity fence",
       ctx do
    Sweeps.self_restore(ctx)
  end

  test "a normal live sweep updates availability, status, and discovery sources without fence events",
       ctx do
    Sweeps.live_update(ctx)
  end

  test "a lock-time revision bump inside an outer transaction retries once using the owned observation",
       ctx do
    SweepRetries.revision_bump(ctx)
  end

  test "an outer-transaction retry does not recount a fresh device that absorbed a stale failure",
       ctx do
    SweepRetries.fresh_device_count(ctx)
  end

  test "a concurrently restored failed probe is pinned in the pre-check before resolution",
       ctx do
    SweepRetries.concurrent_restore(ctx)
  end

  test "a lock-time retry keeps the original fallback timestamp and does not overwrite a newer success",
       ctx do
    SweepRetries.preserve_newer_timestamp(ctx)
  end

  test "a lock-time retry does not reclaim a success row for a retained failure", ctx do
    SweepRetries.retained_failure(ctx)
  end

  test "a quarantined sweep withholds a merged source and writes only availability on the survivor",
       ctx do
    SweepRetries.quarantine(ctx)
  end
end
