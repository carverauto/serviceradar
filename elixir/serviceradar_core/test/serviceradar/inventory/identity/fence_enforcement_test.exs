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

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Edge.AgentGatewaySync
  alias ServiceRadar.Identity.DeviceAliasState
  alias ServiceRadar.Infrastructure.Agent, as: AgentRecord
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceCleanupWorker
  alias ServiceRadar.Inventory.DeviceIdentifier
  alias ServiceRadar.Inventory.EndpointInventoryIngestor
  alias ServiceRadar.Inventory.Identity.Registrar
  alias ServiceRadar.Inventory.IdentityReconciler
  alias ServiceRadar.Inventory.SyncIngestor
  alias ServiceRadar.Repo
  alias ServiceRadar.SweepJobs.SweepGroup
  alias ServiceRadar.SweepJobs.SweepResultsIngestor
  alias ServiceRadar.TestSupport

  require Ash.Query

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
          [:serviceradar, :identity_fence, :fallback]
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

    {:ok, actor: actor, uids: start_supervised!({Agent, fn -> [] end})}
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
    on_exit(fn -> cleanup!(agent_uid) end)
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
    on_exit(fn -> cleanup!(device_uid) end)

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
    on_exit(fn -> cleanup!(agent_uid) end)

    # A second device already owns the MAC the agent host will report.
    mac_owner = "fence-mac-owner-#{System.unique_integer([:positive])}"
    assert :ok = ingest(actor, [update(mac_owner, unique_ip(), "mac-owner", mac)])
    other_uid = owner(stored_mac, actor)
    Agent.update(ctx.uids, &[other_uid | &1])
    on_exit(fn -> cleanup!(other_uid) end)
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
    Agent.update(ctx.uids, &[landed | &1])
    on_exit(fn -> cleanup!(landed) end)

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
    Agent.update(ctx.uids, &[landed | &1])
    on_exit(fn -> cleanup!(landed) end)

    refute landed in [holder.uid, survivor.uid]
    assert %Device{deleted_reason: "merged"} = device!(holder.uid, actor)

    assert_receive {:fence, :stale,
                    %{pipeline: :sync_ingestor, reason: :redirect_target, device_id: ^landed}}
  end

  @tag sandbox: :boxed
  test "an endpoint inventory scan whose device is merged before write lands on the survivor",
       ctx do
    %{actor: actor} = ctx
    source = seed!(ctx, "fence-endpoint-source")
    survivor = seed!(ctx, "fence-endpoint-survivor")
    agent_id = "fence-endpoint-agent-#{System.unique_integer([:positive])}"
    scan_id = "fence-endpoint-scan-#{System.unique_integer([:positive])}"

    register_endpoint_agent!(actor, agent_id, source.uid)

    Application.put_env(:serviceradar_core, :identity_fence_test_hooks, %{
      endpoint_inventory_after_pin: once_fun(fn -> merge!(source.uid, survivor.uid, actor) end)
    })

    payload = endpoint_scan_payload(agent_id, scan_id, source.uid)

    assert {:ok, result} =
             EndpointInventoryIngestor.ingest_report(payload,
               actor: actor,
               upload_object: fn _key, _body, _opts -> {:error, :not_configured} end
             )

    source_uid = source.uid

    assert_receive {:fence, :stale,
                    %{pipeline: :endpoint_inventory_ingestor, device_id: ^source_uid}}

    refute_received {:fence, :abandoned, %{pipeline: :endpoint_inventory_ingestor}}

    assert result.device_uid == survivor.uid
    assert endpoint_scan_device_uids(agent_id) == [survivor.uid]
    assert endpoint_package_device_uids(agent_id) == [survivor.uid]
    assert endpoint_row_count("endpoint_inventory_scans", source.uid) == 0
    assert endpoint_row_count("endpoint_inventory_packages", source.uid) == 0
  end

  @tag sandbox: :boxed
  test "a second transition during endpoint inventory retry abandons the write", ctx do
    %{actor: actor} = ctx
    source = seed!(ctx, "fence-endpoint-storm")
    agent_id = "fence-endpoint-storm-agent-#{System.unique_integer([:positive])}"
    scan_id = "fence-endpoint-storm-scan-#{System.unique_integer([:positive])}"

    register_endpoint_agent!(actor, agent_id, source.uid)

    Application.put_env(:serviceradar_core, :identity_fence_test_hooks, %{
      endpoint_inventory_after_pin: fn ->
        {:ok, current} = Device.get_by_uid(source.uid, false, actor: actor)
        {:ok, _} = Device.bump_identity_revision(current, actor: actor)
      end
    })

    payload = endpoint_scan_payload(agent_id, scan_id, source.uid)

    assert {:error, :identity_fence_stale} =
             EndpointInventoryIngestor.ingest_report(payload,
               actor: actor,
               upload_object: fn _key, _body, _opts -> {:error, :not_configured} end
             )

    source_uid = source.uid

    assert_receive {:fence, :stale,
                    %{pipeline: :endpoint_inventory_ingestor, device_id: ^source_uid}}

    assert_receive {:fence, :abandoned,
                    %{pipeline: :endpoint_inventory_ingestor, device_id: ^source_uid}}

    assert endpoint_scan_device_uids(agent_id) == []
    assert endpoint_package_device_uids(agent_id) == []
  end

  # ---------------------------------------------------------------------------------------

  # An address-only device: DeviceWrites adopts it for a strong-identified write at
  # its address (a provisional IP seed), remapping the write onto it.
  test "a sweep merge between pin and availability upsert withholds the stale source and writes the survivor",
       ctx do
    %{actor: actor} = ctx
    source = seed!(ctx, "fence-sweep-pre-source")
    survivor = seed!(ctx, "fence-sweep-pre-survivor")
    {group, agent_id} = sweep_group!(actor, "fence-sweep-pre")

    Application.put_env(:serviceradar_core, :identity_fence_test_hooks, %{
      sweep_results_ingestor_after_pin:
        once_fun(fn -> assert :ok = merge!(source.uid, survivor.uid, actor) end)
    })

    assert {:ok, _stats} = sweep_ingest(group, agent_id, source.ip, actor)

    source_uid = source.uid
    assert_receive {:fence, :stale, %{pipeline: :sweep_results_ingestor, device_id: ^source_uid}}
    refute_received {:fence, :abandoned, %{pipeline: :sweep_results_ingestor}}

    assert %Device{deleted_reason: "merged"} = refreshed_source = device!(source.uid, actor)
    refute "sweep" in (refreshed_source.discovery_sources || [])
    refute Map.has_key?(refreshed_source.metadata || %{}, "sweep_last_available_at")
    assert availability_agents(source.uid) == []

    assert %Device{deleted_at: nil, is_available: true} =
             refreshed_survivor = device!(survivor.uid, actor)

    assert "sweep" in (refreshed_survivor.discovery_sources || [])
    assert Map.has_key?(refreshed_survivor.metadata || %{}, "sweep_last_available_at")
    assert agent_id in availability_agents(survivor.uid)
  end

  test "a sweep merge between availability upsert and fenced write withholds the stale source and writes the survivor",
       ctx do
    %{actor: actor} = ctx
    source = seed!(ctx, "fence-sweep-lock-source")
    survivor = seed!(ctx, "fence-sweep-lock-survivor")
    {group, agent_id} = sweep_group!(actor, "fence-sweep-lock")

    Application.put_env(:serviceradar_core, :identity_fence_test_hooks, %{
      sweep_results_ingestor_before_fenced_write:
        once_fun(fn -> assert :ok = merge!(source.uid, survivor.uid, actor) end)
    })

    assert {:ok, _stats} = sweep_ingest(group, agent_id, source.ip, actor)

    source_uid = source.uid
    assert_receive {:fence, :stale, %{pipeline: :sweep_results_ingestor, device_id: ^source_uid}}
    refute_received {:fence, :abandoned, %{pipeline: :sweep_results_ingestor}}

    assert %Device{deleted_reason: "merged"} = refreshed_source = device!(source.uid, actor)
    refute "sweep" in (refreshed_source.discovery_sources || [])
    refute Map.has_key?(refreshed_source.metadata || %{}, "sweep_last_available_at")

    assert %Device{deleted_at: nil, is_available: true} =
             refreshed_survivor = device!(survivor.uid, actor)

    assert "sweep" in (refreshed_survivor.discovery_sources || [])
    assert Map.has_key?(refreshed_survivor.metadata || %{}, "sweep_last_available_at")
    assert agent_id in availability_agents(survivor.uid)
  end

  # Hysteresis counts one failed probe once. The retry after a lock-time transition
  # repeats the availability upsert, which rejects a second failure of the same
  # execution, so the failure the first pass already recorded must still be counted.
  test "a failed probe whose device transitions between availability upsert and fenced write is counted once",
       ctx do
    %{actor: actor} = ctx
    target = seed!(ctx, "fence-sweep-lock-failure")
    {group, agent_id} = sweep_group!(actor, "fence-sweep-lock-failure")

    Application.put_env(:serviceradar_core, :identity_fence_test_hooks, %{
      sweep_results_ingestor_before_fenced_write:
        once_fun(fn ->
          {:ok, _} =
            Repo.query(
              "UPDATE platform.ocsf_devices SET identity_revision = identity_revision + 1 WHERE uid = $1",
              [target.uid]
            )
        end)
    })

    assert {:ok, _stats} = sweep_ingest(group, agent_id, target.ip, actor, false)

    target_uid = target.uid
    assert_receive {:fence, :stale, %{pipeline: :sweep_results_ingestor, device_id: ^target_uid}}
    refute_received {:fence, :abandoned, %{pipeline: :sweep_results_ingestor}}

    assert %Device{deleted_at: nil, metadata: metadata} = device!(target.uid, actor)
    assert metadata["sweep_consecutive_failures"] == 1
    assert agent_id in availability_agents(target.uid)
  end

  test "a sweep whose pinned device undergoes two identity transitions is abandoned with telemetry",
       ctx do
    %{actor: actor} = ctx
    target = seed!(ctx, "fence-sweep-abandon")
    {group, agent_id} = sweep_group!(actor, "fence-sweep-abandon")

    Application.put_env(:serviceradar_core, :identity_fence_test_hooks, %{
      sweep_results_ingestor_after_pin: fn ->
        {:ok, _} =
          Repo.query(
            "UPDATE platform.ocsf_devices SET identity_revision = identity_revision + 1 WHERE uid = $1",
            [target.uid]
          )
      end
    })

    assert {:ok, _stats} = sweep_ingest(group, agent_id, target.ip, actor)

    target_uid = target.uid
    assert_receive {:fence, :stale, %{pipeline: :sweep_results_ingestor, device_id: ^target_uid}}
    assert_receive {:fence, :stale, %{pipeline: :sweep_results_ingestor, device_id: ^target_uid}}

    assert_receive {:fence, :abandoned,
                    %{pipeline: :sweep_results_ingestor, device_id: ^target_uid}}

    assert availability_agents(target.uid) == []
    assert refreshed = device!(target.uid, actor)
    refute "sweep" in (refreshed.discovery_sources || [])
    refute Map.has_key?(refreshed.metadata || %{}, "sweep_last_available_at")
  end

  test "a sweep restoring an eligible soft-deleted device does not trip its own identity fence",
       ctx do
    %{actor: actor} = ctx
    target = seed!(ctx, "fence-sweep-restore")
    {group, agent_id} = sweep_group!(actor, "fence-sweep-restore")

    {:ok, live_device} = Device.get_by_uid(target.uid, false, actor: actor)

    {:ok, deleted_device} =
      Device.soft_delete(live_device, "stale_ephemeral", "expiry", actor: actor)

    deleted_revision = deleted_device.identity_revision

    assert {:ok, _stats} = sweep_ingest(group, agent_id, target.ip, actor)

    target_uid = target.uid
    refute_received {:fence, :stale, %{pipeline: :sweep_results_ingestor, device_id: ^target_uid}}

    refute_received {:fence, :abandoned,
                     %{pipeline: :sweep_results_ingestor, device_id: ^target_uid}}

    assert %Device{
             deleted_at: nil,
             deleted_reason: nil,
             is_available: true,
             identity_revision: restored_revision
           } = device!(target.uid, actor)

    assert restored_revision > deleted_revision
    assert agent_id in availability_agents(target.uid)
  end

  test "a normal live sweep updates availability, status, and discovery sources without fence events",
       ctx do
    %{actor: actor} = ctx
    target = seed!(ctx, "fence-sweep-live")
    {group, agent_id} = sweep_group!(actor, "fence-sweep-live")

    assert {:ok, _stats} = sweep_ingest(group, agent_id, target.ip, actor)

    target_uid = target.uid
    refute_received {:fence, :stale, %{pipeline: :sweep_results_ingestor, device_id: ^target_uid}}

    refute_received {:fence, :abandoned,
                     %{pipeline: :sweep_results_ingestor, device_id: ^target_uid}}

    assert %Device{deleted_at: nil, is_available: true} = refreshed = device!(target.uid, actor)
    assert "sweep" in (refreshed.discovery_sources || [])
    assert Map.has_key?(refreshed.metadata || %{}, "sweep_last_available_at")
    assert agent_id in availability_agents(target.uid)
  end

  test "a lock-time revision bump inside an outer transaction retries once using the owned observation",
       ctx do
    %{actor: actor} = ctx
    target = seed!(ctx, "fence-sweep-tx-retry")
    {group, agent_id} = sweep_group!(actor, "fence-sweep-tx-retry")

    Application.put_env(:serviceradar_core, :identity_fence_test_hooks, %{
      sweep_results_ingestor_before_fenced_write:
        once_fun(fn ->
          fn ->
            Repo.query!(
              "UPDATE platform.ocsf_devices SET identity_revision = identity_revision + 1 WHERE uid = $1",
              [target.uid]
            )
          end
          |> Task.async()
          |> Task.await(30_000)
        end)
    })

    assert {:ok, {:ok, _stats}} =
             Repo.transaction(fn -> sweep_ingest(group, agent_id, target.ip, actor) end)

    target_uid = target.uid
    assert_receive {:fence, :stale, %{pipeline: :sweep_results_ingestor, device_id: ^target_uid}}

    refute_received {:fence, :abandoned,
                     %{pipeline: :sweep_results_ingestor, device_id: ^target_uid}}

    assert %Device{deleted_at: nil, is_available: true} = refreshed = device!(target.uid, actor)
    assert "sweep" in (refreshed.discovery_sources || [])
    assert Map.has_key?(refreshed.metadata || %{}, "sweep_last_available_at")
    assert agent_id in availability_agents(target.uid)
  end

  test "an outer-transaction retry does not recount a fresh device that absorbed a stale failure",
       ctx do
    %{actor: actor} = ctx
    device_a = seed!(ctx, "fence-sweep-tx-double-a")
    device_b = seed!(ctx, "fence-sweep-tx-double-b")
    {group, agent_id} = sweep_group!(actor, "fence-sweep-tx-double")

    on_exit(fn ->
      Repo.query!(
        "DELETE FROM platform.device_alias_states WHERE device_id = ANY($1)",
        [[device_a.uid, device_b.uid]]
      )
    end)

    # Move device_a's address to device_b via an alias without locking
    # device_agent_availability (which the outer transaction already holds).
    Application.put_env(:serviceradar_core, :identity_fence_test_hooks, %{
      sweep_results_ingestor_before_fenced_write:
        once_fun(fn ->
          fn ->
            Repo.query!(
              "UPDATE platform.ocsf_devices SET ip = $2, identity_revision = identity_revision + 1 WHERE uid = $1",
              [device_a.uid, unique_ip()]
            )

            {:ok, _alias} =
              DeviceAliasState
              |> Ash.Changeset.for_create(:detect, %{
                device_id: device_b.uid,
                alias_type: :ip,
                alias_value: device_a.ip,
                partition: "default"
              })
              |> Ash.create(actor: actor)
          end
          |> Task.async()
          |> Task.await(30_000)
        end)
    })

    assert {:ok, {:ok, _stats}} =
             Repo.transaction(fn ->
               SweepResultsIngestor.ingest_results(
                 [
                   %{
                     "host_ip" => device_a.ip,
                     "available" => false,
                     "port_results" => [],
                     "icmp_status" => %{"available" => false}
                   },
                   %{
                     "host_ip" => device_b.ip,
                     "available" => false,
                     "port_results" => [],
                     "icmp_status" => %{"available" => false}
                   }
                 ],
                 Ash.UUID.generate(),
                 actor: actor,
                 sweep_group_id: group.id,
                 agent_id: agent_id,
                 authenticated_agent_id: agent_id,
                 authenticated_partition_id: "default",
                 config_version: "fence-sweep-tx-double-#{System.unique_integer([:positive])}"
               )
             end)

    uid_a = device_a.uid
    uid_b = device_b.uid
    assert_receive {:fence, :stale, %{pipeline: :sweep_results_ingestor, device_id: ^uid_a}}
    assert_receive {:fence, :abandoned, %{pipeline: :sweep_results_ingestor, device_id: ^uid_b}}

    assert %Device{deleted_at: nil, metadata: metadata} = device!(device_b.uid, actor)
    assert metadata["sweep_consecutive_failures"] == 1
  end

  test "a concurrently restored failed probe is pinned in the pre-check before resolution",
       ctx do
    %{actor: actor} = ctx
    target = seed!(ctx, "fence-sweep-concurrent-restore")
    {group, agent_id} = sweep_group!(actor, "fence-sweep-concurrent-restore")

    {:ok, live_device} = Device.get_by_uid(target.uid, false, actor: actor)

    {:ok, deleted_device} =
      Device.soft_delete(live_device, "stale_ephemeral", "expiry", actor: actor)

    Application.put_env(:serviceradar_core, :identity_fence_test_hooks, %{
      sweep_results_ingestor_after_pin:
        once_fun(fn ->
          assert %Ash.BulkResult{status: :success} =
                   Device
                   |> Ash.Query.for_read(:read, %{include_deleted: true})
                   |> Ash.Query.filter(uid == ^deleted_device.uid)
                   |> Ash.bulk_update(:restore, %{},
                     actor: actor,
                     return_errors?: true,
                     strategy: [:atomic, :stream]
                   )
        end),
      sweep_results_ingestor_before_fenced_write: fn ->
        Repo.query!(
          "UPDATE platform.ocsf_devices SET identity_revision = identity_revision + 1 WHERE uid = $1",
          [target.uid]
        )
      end
    })

    assert {:ok, _stats} = sweep_ingest(group, agent_id, target.ip, actor, false)

    target_uid = target.uid
    assert_receive {:fence, :stale, %{pipeline: :sweep_results_ingestor, device_id: ^target_uid}}

    assert_receive {:fence, :abandoned,
                    %{pipeline: :sweep_results_ingestor, device_id: ^target_uid}}

    assert %{rows: [[nil]]} =
             Repo.query!(
               "SELECT availability_last_resolved_at FROM platform.ocsf_devices WHERE uid = $1",
               [target.uid]
             )

    assert refreshed = device!(target.uid, actor)
    assert is_nil(refreshed.metadata["sweep_consecutive_failures"])
  end

  test "a lock-time retry keeps the original fallback timestamp and does not overwrite a newer success",
       ctx do
    %{actor: actor} = ctx
    target = seed!(ctx, "fence-sweep-ts-retry")
    {group, agent_id} = sweep_group!(actor, "fence-sweep-ts-retry")

    Application.put_env(:serviceradar_core, :identity_fence_test_hooks, %{
      sweep_results_ingestor_before_fenced_write:
        once_fun(fn ->
          Repo.query!(
            "UPDATE platform.ocsf_devices SET identity_revision = identity_revision + 1 WHERE uid = $1",
            [target.uid]
          )

          Process.sleep(2)
          {:ok, _} = sweep_ingest(group, agent_id, target.ip, actor, true)
        end)
    })

    assert {:ok, _stats} = sweep_ingest(group, agent_id, target.ip, actor, false)

    %{rows: [[is_available]]} =
      Repo.query!(
        "SELECT is_available FROM platform.device_agent_availability WHERE device_uid = $1 AND agent_id = $2",
        [target.uid, agent_id]
      )

    assert is_available == true
  end

  test "a lock-time retry does not reclaim a success row for a retained failure", ctx do
    %{actor: actor} = ctx
    device_a = seed!(ctx, "fence-sweep-reclaim-a")
    device_b = seed!(ctx, "fence-sweep-reclaim-b")
    ip_down = unique_ip()
    {group, agent_id} = sweep_group!(actor, "fence-sweep-reclaim")

    {:ok, _alias} =
      DeviceAliasState
      |> Ash.Changeset.for_create(:detect, %{
        device_id: device_a.uid,
        alias_type: :ip,
        alias_value: ip_down,
        partition: "default"
      })
      |> Ash.create(actor: actor)

    on_exit(fn ->
      Repo.query!(
        "DELETE FROM platform.device_alias_states WHERE device_id = ANY($1)",
        [[device_a.uid, device_b.uid]]
      )
    end)

    Application.put_env(:serviceradar_core, :identity_fence_test_hooks, %{
      sweep_results_ingestor_before_fenced_write:
        once_fun(fn ->
          Repo.query!(
            "UPDATE platform.ocsf_devices SET ip = $2, identity_revision = identity_revision + 1 WHERE uid = $1",
            [device_a.uid, unique_ip()]
          )

          Repo.query!(
            "UPDATE platform.ocsf_devices SET ip = $2, identity_revision = identity_revision + 1 WHERE uid = $1",
            [device_b.uid, device_a.ip]
          )
        end)
    })

    assert {:ok, _stats} =
             SweepResultsIngestor.ingest_results(
               [
                 %{
                   "host_ip" => device_a.ip,
                   "available" => true,
                   "port_results" => [],
                   "icmp_status" => %{"available" => true}
                 },
                 %{
                   "host_ip" => ip_down,
                   "available" => false,
                   "port_results" => [],
                   "icmp_status" => %{"available" => false}
                 }
               ],
               Ash.UUID.generate(),
               actor: actor,
               sweep_group_id: group.id,
               agent_id: agent_id,
               authenticated_agent_id: agent_id,
               authenticated_partition_id: "default",
               config_version: "fence-sweep-reclaim-#{System.unique_integer([:positive])}"
             )

    assert %Device{deleted_at: nil, is_available: true} = device!(device_b.uid, actor)
    refreshed_a = device!(device_a.uid, actor)
    refute Map.has_key?(refreshed_a.metadata || %{}, "sweep_last_available_at")
  end

  test "a quarantined sweep withholds a merged source and writes only availability on the survivor",
       ctx do
    %{actor: actor} = ctx
    source = seed!(ctx, "fence-sweep-quarantine-source")
    survivor = seed!(ctx, "fence-sweep-quarantine-survivor")
    {group, agent_id} = sweep_group!(actor, "fence-sweep-quarantine")
    other_agent = "agent-quarantine-other-#{System.unique_integer([:positive])}"
    execution_id = Ash.UUID.generate()

    assert {:ok, _stats} =
             SweepResultsIngestor.ingest_results(
               [],
               execution_id,
               actor: actor,
               sweep_group_id: group.id,
               agent_id: agent_id,
               authenticated_agent_id: agent_id,
               authenticated_partition_id: "default",
               config_version: "fence-sweep-q1-#{System.unique_integer([:positive])}"
             )

    Application.put_env(:serviceradar_core, :identity_fence_test_hooks, %{
      sweep_results_ingestor_after_pin:
        once_fun(fn -> assert :ok = merge!(source.uid, survivor.uid, actor) end)
    })

    assert {:error, :conflicting_execution_reporter} =
             SweepResultsIngestor.ingest_results(
               [
                 %{
                   "host_ip" => source.ip,
                   "available" => true,
                   "port_results" => [],
                   "icmp_status" => %{"available" => true}
                 }
               ],
               execution_id,
               actor: actor,
               sweep_group_id: group.id,
               agent_id: other_agent,
               authenticated_agent_id: other_agent,
               authenticated_partition_id: "default",
               config_version: "fence-sweep-q2-#{System.unique_integer([:positive])}"
             )

    source_uid = source.uid
    assert_receive {:fence, :stale, %{pipeline: :sweep_results_ingestor, device_id: ^source_uid}}
    assert availability_agents(source.uid) == []
    assert other_agent in availability_agents(survivor.uid)

    refreshed_survivor = device!(survivor.uid, actor)
    refute "sweep" in (refreshed_survivor.discovery_sources || [])
    refute Map.has_key?(refreshed_survivor.metadata || %{}, "sweep_last_available_at")
  end

  defp sweep_group!(actor, prefix) do
    unique = System.unique_integer([:positive])
    agent_id = "agent-#{prefix}-#{unique}"

    {:ok, group} =
      SweepGroup
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Fence #{prefix} #{unique}",
          partition: "default",
          agent_ids: [],
          interval: "1h",
          enabled: false
        },
        actor: actor
      )
      |> Ash.create()

    on_exit(fn -> cleanup_sweep_group!(group.id) end)
    {group, agent_id}
  end

  defp sweep_ingest(group, agent_id, ip, actor, available \\ true) do
    SweepResultsIngestor.ingest_results(
      [
        %{
          "host_ip" => ip,
          "available" => available,
          "port_results" => [],
          "icmp_status" => %{"available" => available}
        }
      ],
      Ash.UUID.generate(),
      actor: actor,
      sweep_group_id: group.id,
      agent_id: agent_id,
      authenticated_agent_id: agent_id,
      authenticated_partition_id: "default",
      config_version: "fence-sweep-#{System.unique_integer([:positive])}"
    )
  end

  defp availability_agents(uid) do
    List.flatten(
      Repo.query!(
        "SELECT agent_id FROM platform.device_agent_availability WHERE device_uid = $1 ORDER BY agent_id",
        [uid]
      ).rows
    )
  end

  defp cleanup_sweep_group!(group_id) do
    group_uuid = Ecto.UUID.dump!(group_id)

    executions =
      List.flatten(
        Repo.query!(
          "SELECT id FROM platform.sweep_group_executions WHERE sweep_group_id = $1",
          [group_uuid]
        ).rows
      )

    Repo.query!("DELETE FROM platform.sweep_host_results WHERE execution_id = ANY($1)", [
      executions
    ])

    Repo.query!(
      "DELETE FROM platform.sweep_group_execution_versions WHERE version_source_id = ANY($1)",
      [executions]
    )

    Repo.query!("DELETE FROM platform.sweep_group_executions WHERE id = ANY($1)", [executions])

    Repo.query!("DELETE FROM platform.sweep_group_versions WHERE version_source_id = $1", [
      group_uuid
    ])

    Repo.query!("DELETE FROM platform.sweep_groups WHERE id = $1", [group_uuid])
  end

  defp address_only_holder!(ctx) do
    uid = "sr:" <> Ecto.UUID.generate()
    ip = unique_ip()

    {:ok, _} =
      Device
      |> Ash.Changeset.for_create(:create, %{uid: uid, ip: ip})
      |> Ash.create(actor: ctx.actor)

    Agent.update(ctx.uids, &[uid | &1])
    on_exit(fn -> cleanup!(uid) end)
    %{uid: uid, ip: ip}
  end

  # Runs `fun` once, in another process (its own connection, committing on its own),
  # after DeviceWrites has chosen its active-IP holders and before it writes.
  defp once_before_write(fun) do
    run = once_fun(fn -> fun |> Task.async() |> Task.await(30_000) end)

    Application.put_env(:serviceradar_core, :device_writes_test_hooks, %{
      after_active_ip_precheck: run
    })
  end

  defp agent_attrs(agent_id, ip) do
    %{
      hostname: agent_id,
      os: "linux",
      arch: "amd64",
      partition: "default",
      source_ip: ip,
      capabilities: [],
      host_macs: []
    }
  end

  defp seed!(%{actor: actor, uids: uids}, name) do
    integration_id = "#{name}-#{System.unique_integer([:positive])}"
    ip = unique_ip()

    assert :ok = ingest(actor, [update(integration_id, ip, name, nil)])

    uid = owner(integration_id, actor)
    Agent.update(uids, &[uid | &1])
    on_exit(fn -> cleanup!(uid) end)

    %{uid: uid, integration_id: integration_id, ip: ip}
  end

  defp ingest(actor, updates), do: SyncIngestor.ingest_updates(updates, actor: actor)

  defp update(integration_id, ip, hostname, mac) do
    base = %{
      "ip" => ip,
      "hostname" => hostname,
      "source" => "integration-test",
      "metadata" => %{
        "integration_type" => "test-integration",
        "integration_id" => integration_id
      }
    }

    if mac, do: Map.put(base, "mac", mac), else: base
  end

  # A source that already knows the device by uid (NetBox-style).
  defp uid_update(uid, ip, hostname) do
    %{
      "device_id" => uid,
      "ip" => ip,
      "hostname" => hostname,
      "source" => "netbox",
      "metadata" => %{}
    }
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
      sync_ingestor_after_pin: fun
    })
  end

  defp merge!(from, to, actor) do
    IdentityReconciler.merge_devices(from, to, actor: actor, reason: "manual_merge")
  end

  defp purge!(uid),
    do: DeviceCleanupWorker.hard_delete_records(%{deleted: 0, errors: 0}, [%{uid: uid}])

  defp device!(uid, actor) do
    {:ok, device} = Device.get_by_uid(uid, true, actor: actor)
    device
  end

  defp owner(value, actor) do
    DeviceIdentifier
    |> Ash.Query.filter(identifier_value == ^value)
    |> Ash.read!(actor: actor)
    |> case do
      [%DeviceIdentifier{device_id: uid}] -> uid
      other -> flunk("expected one identifier row for #{value}, got #{inspect(other)}")
    end
  end

  # Committed fixtures need guarded identity teardown as well as their audit cleanup.
  defp cleanup!(uid) do
    Repo.query!("DELETE FROM platform.device_agent_availability WHERE device_uid = $1", [uid])
    Repo.query!("DELETE FROM platform.device_revival_audit WHERE device_uid = $1", [uid])
    TestSupport.delete_device_fixtures!([uid])

    Repo.query!(
      "DELETE FROM platform.merge_audit WHERE from_device_id = $1 OR to_device_id = $1",
      [uid]
    )

    %{rows: [[0]]} =
      Repo.query!("SELECT count(*) FROM platform.ocsf_devices WHERE uid = $1", [uid])
  end

  defp register_endpoint_agent!(actor, agent_id, device_uid) do
    AgentRecord
    |> Ash.Changeset.for_create(
      :register_connected,
      %{
        uid: agent_id,
        name: agent_id,
        type_id: 0,
        device_uid: device_uid,
        capabilities: ["endpoint-inventory"]
      },
      actor: actor
    )
    |> Ash.create!(actor: actor)
  end

  defp endpoint_scan_payload(agent_id, scan_id, cached_device_uid) do
    now = DateTime.to_iso8601(DateTime.utc_now())

    %{
      "schema_version" => "serviceradar.endpoint_inventory.scan.v1",
      "agent_id" => agent_id,
      "scan_id" => scan_id,
      "device_uid" => cached_device_uid,
      "collector_version" => "endpoint-inventory-fence-test",
      "state" => "scanned",
      "coverage_state" => "complete",
      "last_scan_at" => now,
      "last_successful_scan_at" => now,
      "enabled_plugins" => ["dpkg"],
      "packages" => [
        %{
          "name" => "example-pkg",
          "version" => "1.0.0",
          "architecture" => "amd64",
          "package_manager" => "dpkg",
          "ecosystem" => "deb",
          "purl" => "pkg:deb/debian/example-pkg@1.0.0?arch=amd64"
        }
      ]
    }
  end

  defp endpoint_scan_device_uids(agent_id) do
    %{rows: rows} =
      Repo.query!(
        "SELECT device_uid FROM platform.endpoint_inventory_scans WHERE agent_id = $1",
        [agent_id]
      )

    Enum.map(rows, fn [uid] -> uid end)
  end

  defp endpoint_package_device_uids(agent_id) do
    %{rows: rows} =
      Repo.query!(
        "SELECT device_uid FROM platform.endpoint_inventory_packages WHERE agent_id = $1",
        [agent_id]
      )

    Enum.map(rows, fn [uid] -> uid end)
  end

  defp endpoint_row_count(table, device_uid) do
    %{rows: [[count]]} =
      Repo.query!("SELECT count(*) FROM platform.#{table} WHERE device_uid = $1", [device_uid])

    count
  end

  defp unique_ip do
    n = System.unique_integer([:positive, :monotonic])
    "192.0.2.#{rem(n, 54) + 200}"
  end

  # Invented MAC in the IANA 00:00:5E block, unique for the VM and clear of the
  # 00:00:5E:00:53:xx addresses other suites hard-code (unboxed rows are committed).
  defp doc_mac do
    n = [:positive, :monotonic] |> System.unique_integer() |> rem(0x10000)
    <<a, b>> = <<n::16>>

    "00:00:5E:F1:" <>
      Enum.map_join([a, b], ":", &(&1 |> Integer.to_string(16) |> String.pad_leading(2, "0")))
  end
end
