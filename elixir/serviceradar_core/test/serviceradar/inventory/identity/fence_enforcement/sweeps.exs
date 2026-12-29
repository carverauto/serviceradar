defmodule ServiceRadar.Inventory.Identity.FenceEnforcementTest.Sweeps do
  @moduledoc false

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1]
  import ServiceRadar.Inventory.Identity.FenceEnforcementTest.Fixtures

  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Repo
  alias ServiceRadar.SweepJobs.SweepGroup
  alias ServiceRadar.SweepJobs.SweepResultsIngestor

  def merge_before_upsert(ctx) do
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

  def merge_after_upsert(ctx) do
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
  def failed_probe_transition(ctx) do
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

  def repeated_transition(ctx) do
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

  def self_restore(ctx) do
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

  def live_update(ctx) do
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

  def sweep_group!(actor, prefix) do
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

  def sweep_ingest(group, agent_id, ip, actor, available \\ true) do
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

  def availability_agents(uid) do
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
end
