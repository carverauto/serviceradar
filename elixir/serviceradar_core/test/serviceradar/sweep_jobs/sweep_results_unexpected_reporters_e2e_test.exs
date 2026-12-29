defmodule ServiceRadar.SweepJobs.SweepResultsUnexpectedReportersE2ETest do
  use ServiceRadar.DataCase, async: false

  import Ecto.Query, only: [from: 2]
  import ServiceRadar.TestSupport.SweepResultsFixtures

  alias ServiceRadar.Identity.DeviceAliasState
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceAgentAvailability
  alias ServiceRadar.NetworkDiscovery.MapperJob
  alias ServiceRadar.Repo
  alias ServiceRadar.SweepJobs.SweepGroupExecution
  alias ServiceRadar.SweepJobs.SweepResultsIngestor

  require Ash.Query

  @moduletag :integration

  setup_all :start_sweep_core
  setup :sweep_context

  describe "persisted reporter expectation" do
    test "unknown reporters cannot supersede running group executions", %{actor: actor} do
      unique_id = Ash.UUID.generate()
      claimed_agent = "supersede-claimed-#{unique_id}"
      other_agent = "supersede-other-#{unique_id}"
      Enum.each([claimed_agent, other_agent], &register_reporter!(actor, &1))

      group = reporter_group!(actor, unique_id, "unknown-supersession", [claimed_agent])
      claimed_execution = running_execution!(actor, group.id, claimed_agent)
      other_execution = running_execution!(actor, group.id, other_agent)

      assert {:error, :conflicting_execution_reporter} =
               SweepResultsIngestor.ingest_results([], Ash.UUID.generate(),
                 actor: actor,
                 sweep_group_id: group.id,
                 agent_id: claimed_agent,
                 config_version: "body-only-#{unique_id}"
               )

      assert Repo.get!(SweepGroupExecution, claimed_execution.id).status == :running
      assert Repo.get!(SweepGroupExecution, other_execution.id).status == :running

      assert {:error, :conflicting_execution_reporter} =
               SweepResultsIngestor.ingest_results([], Ash.UUID.generate(),
                 actor: actor,
                 sweep_group_id: group.id,
                 config_version: "unattributed-#{unique_id}"
               )

      assert Repo.get!(SweepGroupExecution, claimed_execution.id).status == :running
      assert Repo.get!(SweepGroupExecution, other_execution.id).status == :running
    end

    test "unknown reports retain forensic anchors without inventory or mapper side effects", %{
      actor: actor
    } do
      unique_id = Ash.UUID.generate()
      claimed_agent = "unknown-side-effects-#{unique_id}"
      register_reporter!(actor, claimed_agent)

      alias_ip = unique_ip("unknown-alias-#{unique_id}")
      deleted_ip = unique_ip("unknown-deleted-#{unique_id}")
      provisional_ip = unique_ip("unknown-provisional-#{unique_id}")

      alias_device = reporter_device!(actor, unique_id, "unknown-alias", false)

      deleted_device =
        reporter_device!(actor, unique_id, "unknown-deleted", false, ip: deleted_ip)

      assert {:ok, alias_state} =
               DeviceAliasState.create_detected(
                 %{
                   device_id: alias_device.uid,
                   partition: "default",
                   alias_type: :ip,
                   alias_value: alias_ip,
                   metadata: %{}
                 },
                 actor: actor
               )

      assert {:ok, _deleted} =
               deleted_device
               |> Ash.Changeset.for_update(
                 :soft_delete,
                 %{deleted_reason: "unknown reporter test", deleted_by: "task-6-review"},
                 actor: actor
               )
               |> Ash.update(actor: actor)

      deleted_before = include_deleted_device!(actor, deleted_device.uid)
      assert %DateTime{} = deleted_before.deleted_at

      group =
        reporter_group!(actor, unique_id, "unknown-side-effects", [claimed_agent], %{
          static_targets: [provisional_ip]
        })

      assert {:ok, mapper_job} =
               MapperJob
               |> Ash.Changeset.for_create(
                 :create,
                 %{
                   name: "Unknown reporter mapper #{unique_id}",
                   partition: "default",
                   discovery_mode: :snmp,
                   discovery_type: :full
                 },
                 actor: actor
               )
               |> Ash.create(actor: actor)

      test_pid = self()

      dispatcher = fn job, opts ->
        send(test_pid, {:unknown_reporter_mapper_dispatch, job.id, Keyword.get(opts, :seeds)})
        {:ok, "unknown-reporter-command-#{unique_id}"}
      end

      execution_id = Ash.UUID.generate()

      assert {:error, :conflicting_execution_reporter} =
               SweepResultsIngestor.ingest_results(
                 Enum.map([alias_ip, deleted_ip, provisional_ip], &available_result/1),
                 execution_id,
                 actor: actor,
                 sweep_group_id: group.id,
                 agent_id: claimed_agent,
                 config_version: "unknown-side-effects-#{unique_id}",
                 mapper_promotion_opts: [dispatcher: dispatcher, cooldown_seconds: 900]
               )

      assert {:ok, alias_after} = Ash.get(DeviceAliasState, alias_state.id, actor: actor)
      deleted_after = include_deleted_device!(actor, deleted_device.uid)

      assert {:ok, provisional_page} =
               Device
               |> Ash.Query.filter(ip == ^provisional_ip and partition == "default")
               |> Ash.read(actor: actor)

      [provisional] = results_from(provisional_page)
      alias_device_after = reload_device!(actor, alias_device.uid)

      forensic_uids = [alias_device.uid, deleted_device.uid, provisional.uid]

      forensic_rows =
        Repo.all(
          from(a in DeviceAgentAvailability,
            where: a.agent_id == ^claimed_agent and a.device_uid in ^forensic_uids,
            select: {a.device_uid, a.execution_id, a.metadata}
          )
        )

      assert %{
               alias_state: alias_after.state,
               alias_sightings: alias_after.sighting_count,
               alias_sources: alias_device_after.discovery_sources,
               alias_mapper_metadata?:
                 Map.has_key?(alias_device_after.metadata || %{}, "sweep_mapper_promotion"),
               deleted_at: deleted_before.deleted_at,
               deleted_sources: deleted_after.discovery_sources,
               deleted_mapper_metadata?:
                 Map.has_key?(deleted_after.metadata || %{}, "sweep_mapper_promotion"),
               provisional_available: provisional.is_available,
               provisional_mapper_metadata?:
                 Map.has_key?(provisional.metadata || %{}, "sweep_mapper_promotion"),
               execution: Repo.get(SweepGroupExecution, execution_id),
               host_result_count: length(host_result_snapshots(actor, execution_id)),
               audit_count: execution_audit_count(execution_id),
               forensic_rows:
                 forensic_rows
                 |> Enum.map(fn {uid, row_execution_id, metadata} ->
                   {uid, row_execution_id, metadata["sweep_reporter_expectation"]}
                 end)
                 |> Enum.sort()
             } == %{
               alias_state: :detected,
               alias_sightings: 1,
               alias_sources: ["manual"],
               alias_mapper_metadata?: false,
               deleted_at: deleted_after.deleted_at,
               deleted_sources: ["manual"],
               deleted_mapper_metadata?: false,
               provisional_available: false,
               provisional_mapper_metadata?: false,
               execution: nil,
               host_result_count: 0,
               audit_count: 0,
               forensic_rows:
                 forensic_uids
                 |> Enum.map(&{&1, nil, "unknown"})
                 |> Enum.sort()
             }

      assert %DateTime{} = deleted_after.deleted_at
      mapper_job_id = mapper_job.id
      refute_receive {:unknown_reporter_mapper_dispatch, ^mapper_job_id, _seeds}
    end

    test "an unexpected reporter mutates only its explicitly configured availability device", %{
      actor: actor
    } do
      unique_id = Ash.UUID.generate()
      expected_agent = "unexpected-side-effects-expected-#{unique_id}"
      unexpected_agent = "unexpected-side-effects-reporter-#{unique_id}"
      Enum.each([expected_agent, unexpected_agent], &register_reporter!(actor, &1))

      alias_ip = unique_ip("unexpected-alias-#{unique_id}")
      unconfigured_ip = unique_ip("unexpected-unconfigured-#{unique_id}")
      configured_ip = unique_ip("unexpected-configured-#{unique_id}")

      alias_device = reporter_device!(actor, unique_id, "unexpected-alias", false)

      unconfigured_device =
        reporter_device!(actor, unique_id, "unexpected-unconfigured", false, ip: unconfigured_ip)

      configured_device =
        reporter_device!(actor, unique_id, "unexpected-configured", false,
          ip: configured_ip,
          availability_source_agent_id: unexpected_agent
        )

      assert {:ok, alias_state} =
               DeviceAliasState.create_detected(
                 %{
                   device_id: alias_device.uid,
                   partition: "default",
                   alias_type: :ip,
                   alias_value: alias_ip,
                   metadata: %{}
                 },
                 actor: actor
               )

      Enum.each([unconfigured_device, configured_device], fn device ->
        assert {:ok, _deleted} =
                 device
                 |> Ash.Changeset.for_update(
                   :soft_delete,
                   %{deleted_reason: "unexpected reporter test", deleted_by: "task-6-review"},
                   actor: actor
                 )
                 |> Ash.update(actor: actor)
      end)

      unconfigured_deleted_at = include_deleted_device!(actor, unconfigured_device.uid).deleted_at
      assert %DateTime{} = unconfigured_deleted_at
      assert %DateTime{} = include_deleted_device!(actor, configured_device.uid).deleted_at

      group =
        reporter_group!(actor, unique_id, "unexpected-side-effects", [expected_agent])

      assert {:ok, mapper_job} =
               MapperJob
               |> Ash.Changeset.for_create(
                 :create,
                 %{
                   name: "Unexpected reporter mapper #{unique_id}",
                   partition: "default",
                   discovery_mode: :snmp,
                   discovery_type: :full
                 },
                 actor: actor
               )
               |> Ash.create(actor: actor)

      test_pid = self()

      dispatcher = fn job, opts ->
        send(test_pid, {:unexpected_reporter_mapper_dispatch, job.id, Keyword.get(opts, :seeds)})
        {:ok, "unexpected-reporter-command-#{unique_id}"}
      end

      execution_id = Ash.UUID.generate()

      assert {:ok, stats} =
               SweepResultsIngestor.ingest_results(
                 Enum.map([alias_ip, unconfigured_ip, configured_ip], &available_result/1),
                 execution_id,
                 actor: actor,
                 sweep_group_id: group.id,
                 agent_id: unexpected_agent,
                 authenticated_agent_id: unexpected_agent,
                 config_version: "unexpected-side-effects-#{unique_id}",
                 mapper_promotion_opts: [dispatcher: dispatcher, cooldown_seconds: 900]
               )

      assert {:ok, alias_after} = Ash.get(DeviceAliasState, alias_state.id, actor: actor)
      alias_device_after = reload_device!(actor, alias_device.uid)
      unconfigured_after = include_deleted_device!(actor, unconfigured_device.uid)
      configured_after = include_deleted_device!(actor, configured_device.uid)

      assert {:ok, configured_forensic_row} =
               DeviceAgentAvailability.get_by_device_agent(
                 configured_device.uid,
                 unexpected_agent,
                 actor: actor
               )

      assert %{
               alias_state: alias_after.state,
               alias_sightings: alias_after.sighting_count,
               alias_sources: alias_device_after.discovery_sources,
               alias_available: alias_device_after.is_available,
               alias_mapper_metadata?:
                 Map.has_key?(alias_device_after.metadata || %{}, "sweep_mapper_promotion"),
               unconfigured_deleted_at: unconfigured_after.deleted_at,
               unconfigured_sources: unconfigured_after.discovery_sources,
               unconfigured_mapper_metadata?:
                 Map.has_key?(unconfigured_after.metadata || %{}, "sweep_mapper_promotion"),
               configured_deleted_at: configured_after.deleted_at,
               configured_sources: Enum.sort(configured_after.discovery_sources),
               configured_available: configured_after.is_available,
               configured_mapper_metadata?:
                 Map.has_key?(configured_after.metadata || %{}, "sweep_mapper_promotion"),
               forensic_expectation:
                 configured_forensic_row.metadata["sweep_reporter_expectation"],
               host_result_count: length(host_result_snapshots(actor, execution_id)),
               mapper_stats:
                 Map.take(stats, [
                   :mapper_dispatched,
                   :mapper_failed,
                   :mapper_skipped,
                   :mapper_suppressed
                 ])
             } == %{
               alias_state: :detected,
               alias_sightings: 1,
               alias_sources: ["manual"],
               alias_available: false,
               alias_mapper_metadata?: false,
               unconfigured_deleted_at: unconfigured_deleted_at,
               unconfigured_sources: ["manual"],
               unconfigured_mapper_metadata?: false,
               configured_deleted_at: nil,
               configured_sources: ["manual", "sweep"],
               configured_available: true,
               configured_mapper_metadata?: false,
               forensic_expectation: "unexpected",
               host_result_count: 3,
               mapper_stats: %{
                 mapper_dispatched: 0,
                 mapper_failed: 0,
                 mapper_skipped: 0,
                 mapper_suppressed: 0
               }
             }

      mapper_job_id = mapper_job.id
      refute_receive {:unexpected_reporter_mapper_dispatch, ^mapper_job_id, _seeds}
    end
  end

  defp running_execution!(actor, sweep_group_id, agent_id) do
    assert {:ok, execution} =
             SweepGroupExecution
             |> Ash.Changeset.for_create(
               :start,
               %{
                 sweep_group_id: sweep_group_id,
                 agent_id: agent_id,
                 config_version: "running-#{Ash.UUID.generate()}"
               },
               actor: actor
             )
             |> Ash.create(actor: actor)

    execution
  end
end
