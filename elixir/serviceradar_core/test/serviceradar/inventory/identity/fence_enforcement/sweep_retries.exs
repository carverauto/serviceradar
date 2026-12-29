defmodule ServiceRadar.Inventory.Identity.FenceEnforcementTest.SweepRetries do
  @moduledoc false

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1]
  import ServiceRadar.Inventory.Identity.FenceEnforcementTest.Fixtures
  import ServiceRadar.Inventory.Identity.FenceEnforcementTest.Sweeps

  alias ServiceRadar.Identity.DeviceAliasState
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Repo
  alias ServiceRadar.SweepJobs.SweepResultsIngestor

  require Ash.Query

  def revision_bump(ctx) do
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

  def fresh_device_count(ctx) do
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

  def concurrent_restore(ctx) do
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

  def preserve_newer_timestamp(ctx) do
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

  def retained_failure(ctx) do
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

  def quarantine(ctx) do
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
end
