defmodule ServiceRadar.SweepJobs.SweepResultsReporterIdentityE2ETest do
  use ServiceRadar.DataCase, async: false

  import ServiceRadar.TestSupport.SweepResultsFixtures

  alias ExUnit.CaptureLog
  alias ServiceRadar.Inventory.DeviceAgentAvailability
  alias ServiceRadar.Repo
  alias ServiceRadar.SweepJobs.SweepGroupExecution
  alias ServiceRadar.SweepJobs.SweepResultsIngestor

  @moduletag :integration

  setup_all :start_sweep_core
  setup :sweep_context

  describe "persisted reporter expectation" do
    test "missing or unresolved group identity fails closed", %{actor: actor} do
      unique_id = Ash.UUID.generate()
      agent_id = "missing-group-#{unique_id}"
      device = reporter_device!(actor, unique_id, "missing-group", false)
      result = available_result(device.ip)

      assert {:error, :missing_sweep_group_id} =
               SweepResultsIngestor.ingest_results(
                 [result],
                 Ash.UUID.generate(),
                 actor: actor,
                 agent_id: agent_id,
                 authenticated_agent_id: agent_id,
                 config_version: "missing-group-#{unique_id}"
               )

      unresolved_execution_id = Ash.UUID.generate()

      assert {:error, :unresolved_sweep_group} =
               SweepResultsIngestor.ingest_results(
                 [result],
                 unresolved_execution_id,
                 actor: actor,
                 sweep_group_id: Ash.UUID.generate(),
                 agent_id: agent_id,
                 authenticated_agent_id: agent_id,
                 config_version: "unresolved-group-#{unique_id}"
               )

      refute reload_device!(actor, device.uid).is_available
      assert is_nil(Repo.get(SweepGroupExecution, unresolved_execution_id))

      assert is_nil(
               Repo.get_by(DeviceAgentAvailability, device_uid: device.uid, agent_id: agent_id)
             )
    end

    test "authenticated identity controls classification when a payload identity differs", %{
      actor: actor
    } do
      unique_id = Ash.UUID.generate()
      selected_agent = "selected-auth-#{unique_id}"
      unexpected_agent = "unexpected-auth-#{unique_id}"
      Enum.each([selected_agent, unexpected_agent], &register_reporter!(actor, &1))

      unexpected_device = reporter_device!(actor, unique_id, "auth-unexpected", false)
      expected_device = reporter_device!(actor, unique_id, "auth-expected", false)
      group = reporter_group!(actor, unique_id, "identity-mismatch", [selected_agent])

      unexpected_log =
        CaptureLog.capture_log(fn ->
          assert {:ok, _} =
                   SweepResultsIngestor.ingest_results(
                     [available_result(unexpected_device.ip)],
                     Ash.UUID.generate(),
                     actor: actor,
                     sweep_group_id: group.id,
                     agent_id: selected_agent,
                     authenticated_agent_id: unexpected_agent,
                     config_version: "auth-unexpected-#{unique_id}"
                   )
        end)

      assert unexpected_log =~ "SWEEP REPORTER IDENTITY MISMATCH"
      refute reload_device!(actor, unexpected_device.uid).is_available

      assert {:ok, unexpected_row} =
               DeviceAgentAvailability.get_by_device_agent(
                 unexpected_device.uid,
                 unexpected_agent,
                 actor: actor
               )

      assert unexpected_row.metadata["sweep_reporter_expectation"] == "unexpected"
      assert unexpected_row.metadata["sweep_reported_agent_id"] == selected_agent

      expected_log =
        CaptureLog.capture_log(fn ->
          assert {:ok, _} =
                   SweepResultsIngestor.ingest_results(
                     [available_result(expected_device.ip)],
                     Ash.UUID.generate(),
                     actor: actor,
                     sweep_group_id: group.id,
                     agent_id: unexpected_agent,
                     authenticated_agent_id: selected_agent,
                     config_version: "auth-expected-#{unique_id}"
                   )
        end)

      assert expected_log =~ "SWEEP REPORTER IDENTITY MISMATCH"
      assert reload_device!(actor, expected_device.uid).is_available

      assert {:ok, expected_row} =
               DeviceAgentAvailability.get_by_device_agent(
                 expected_device.uid,
                 selected_agent,
                 actor: actor
               )

      assert expected_row.metadata["sweep_reporter_expectation"] == "expected"
      assert expected_row.metadata["sweep_reported_agent_id"] == unexpected_agent
    end

    test "the execution FK is authoritative when a later payload names another group", %{
      actor: actor
    } do
      unique_id = Ash.UUID.generate()
      agent_id = "execution-owner-#{unique_id}"
      register_reporter!(actor, agent_id)

      device = reporter_device!(actor, unique_id, "execution-owner", false)
      execution_group = reporter_group!(actor, unique_id, "execution-group", [agent_id])
      conflicting_group = reporter_group!(actor, unique_id, "payload-group", [agent_id])
      execution_id = Ash.UUID.generate()

      assert {:ok, _} =
               ingest_report(
                 actor,
                 execution_group.id,
                 agent_id,
                 unavailable_result(device.ip),
                 execution_id: execution_id
               )

      assert {:ok, _} =
               ingest_report(
                 actor,
                 conflicting_group.id,
                 agent_id,
                 available_result(device.ip),
                 execution_id: execution_id
               )

      refute reload_device!(actor, device.uid).is_available

      assert {:ok, row} =
               DeviceAgentAvailability.get_by_device_agent(device.uid, agent_id, actor: actor)

      assert row.sweep_group_id == execution_group.id
      assert row.metadata["sweep_reporter_expectation"] == "unknown"
      assert row.metadata["sweep_resolved_group_id"] == execution_group.id
    end

    test "an authenticated reporter cannot reuse another reporter's execution", %{
      actor: actor
    } do
      unique_id = Ash.UUID.generate()
      agent_a = "execution-agent-a-#{unique_id}"
      agent_b = "execution-agent-b-#{unique_id}"
      Enum.each([agent_a, agent_b], &register_reporter!(actor, &1))

      device_a = reporter_device!(actor, unique_id, "execution-agent-a", false)
      device_b = reporter_device!(actor, unique_id, "execution-agent-b", false)
      group = reporter_group!(actor, unique_id, "execution-agent-owner", [agent_a, agent_b])
      execution_id = Ash.UUID.generate()

      assert {:ok, _} =
               SweepResultsIngestor.ingest_results(
                 [available_result(device_a.ip)],
                 execution_id,
                 actor: actor,
                 sweep_group_id: group.id,
                 agent_id: agent_a,
                 authenticated_agent_id: agent_a,
                 config_version: "execution-agent-a-#{unique_id}",
                 request_id: "request-a-#{unique_id}",
                 banner_grab_summary: %{"sweep_banner_grab_probes_total" => 1}
               )

      execution_before = execution_snapshot(execution_id)
      host_results_before = host_result_snapshots(actor, execution_id)
      audit_count_before = execution_audit_count(execution_id)

      result =
        SweepResultsIngestor.ingest_results(
          [available_result(device_b.ip)],
          execution_id,
          actor: actor,
          sweep_group_id: group.id,
          agent_id: agent_b,
          authenticated_agent_id: agent_b,
          config_version: "execution-agent-b-#{unique_id}",
          request_id: "request-b-#{unique_id}",
          banner_grab_summary: %{"sweep_banner_grab_probes_total" => 99}
        )

      assert {:ok, forensic_row} =
               DeviceAgentAvailability.get_by_device_agent(device_b.uid, agent_b, actor: actor)

      assert %{
               result: result,
               forensic_execution_id: forensic_row.execution_id,
               forensic_expectation: forensic_row.metadata["sweep_reporter_expectation"],
               canonical_available: reload_device!(actor, device_b.uid).is_available,
               execution: execution_snapshot(execution_id),
               host_results: host_result_snapshots(actor, execution_id),
               audit_count: execution_audit_count(execution_id)
             } == %{
               result: {:error, :conflicting_execution_reporter},
               forensic_execution_id: nil,
               forensic_expectation: "unknown",
               canonical_available: false,
               execution: execution_before,
               host_results: host_results_before,
               audit_count: audit_count_before
             }
    end

    test "a body-only claim cannot reuse an authenticated reporter's execution", %{
      actor: actor
    } do
      unique_id = Ash.UUID.generate()
      agent_id = "execution-body-only-#{unique_id}"
      register_reporter!(actor, agent_id)

      owner_device = reporter_device!(actor, unique_id, "execution-body-owner", false)
      forensic_device = reporter_device!(actor, unique_id, "execution-body-forensic", false)
      group = reporter_group!(actor, unique_id, "execution-body-only", [agent_id])
      execution_id = Ash.UUID.generate()

      assert {:ok, _} =
               SweepResultsIngestor.ingest_results(
                 [available_result(owner_device.ip)],
                 execution_id,
                 actor: actor,
                 sweep_group_id: group.id,
                 agent_id: agent_id,
                 authenticated_agent_id: agent_id,
                 config_version: "execution-body-owner-#{unique_id}",
                 request_id: "request-owner-#{unique_id}",
                 banner_grab_summary: %{"sweep_banner_grab_probes_total" => 1}
               )

      execution_before = execution_snapshot(execution_id)
      host_results_before = host_result_snapshots(actor, execution_id)
      audit_count_before = execution_audit_count(execution_id)

      result =
        SweepResultsIngestor.ingest_results(
          [available_result(forensic_device.ip)],
          execution_id,
          actor: actor,
          sweep_group_id: group.id,
          agent_id: agent_id,
          config_version: "execution-body-forensic-#{unique_id}",
          request_id: "request-forensic-#{unique_id}",
          banner_grab_summary: %{"sweep_banner_grab_probes_total" => 99}
        )

      assert {:ok, forensic_row} =
               DeviceAgentAvailability.get_by_device_agent(
                 forensic_device.uid,
                 agent_id,
                 actor: actor
               )

      assert %{
               result: result,
               forensic_execution_id: forensic_row.execution_id,
               forensic_expectation: forensic_row.metadata["sweep_reporter_expectation"],
               canonical_available: reload_device!(actor, forensic_device.uid).is_available,
               execution: execution_snapshot(execution_id),
               host_results: host_result_snapshots(actor, execution_id),
               audit_count: execution_audit_count(execution_id)
             } == %{
               result: {:error, :conflicting_execution_reporter},
               forensic_execution_id: nil,
               forensic_expectation: "unknown",
               canonical_available: false,
               execution: execution_before,
               host_results: host_results_before,
               audit_count: audit_count_before
             }
    end

    test "a body-only claim cannot create an execution before an authenticated retry", %{
      actor: actor
    } do
      unique_id = Ash.UUID.generate()
      agent_id = "execution-body-first-#{unique_id}"
      register_reporter!(actor, agent_id)

      device = reporter_device!(actor, unique_id, "execution-body-first", false)
      group = reporter_group!(actor, unique_id, "execution-body-first", [agent_id])
      execution_id = Ash.UUID.generate()

      result =
        SweepResultsIngestor.ingest_results(
          [available_result(device.ip)],
          execution_id,
          actor: actor,
          sweep_group_id: group.id,
          agent_id: agent_id,
          config_version: "execution-body-first-#{unique_id}",
          request_id: "request-body-first-#{unique_id}",
          scanner_metrics: %{"duration_ms" => 99},
          banner_grab_summary: %{"sweep_banner_grab_probes_total" => 99}
        )

      assert {:ok, forensic_row} =
               DeviceAgentAvailability.get_by_device_agent(device.uid, agent_id, actor: actor)

      assert %{
               result: result,
               forensic_execution_id: forensic_row.execution_id,
               forensic_expectation: forensic_row.metadata["sweep_reporter_expectation"],
               canonical_available: reload_device!(actor, device.uid).is_available,
               execution: Repo.get(SweepGroupExecution, execution_id),
               host_results: host_result_snapshots(actor, execution_id),
               audit_count: execution_audit_count(execution_id)
             } == %{
               result: {:error, :conflicting_execution_reporter},
               forensic_execution_id: nil,
               forensic_expectation: "unknown",
               canonical_available: false,
               execution: nil,
               host_results: [],
               audit_count: 0
             }

      assert {:ok, _} =
               SweepResultsIngestor.ingest_results(
                 [available_result(device.ip)],
                 execution_id,
                 actor: actor,
                 sweep_group_id: group.id,
                 agent_id: agent_id,
                 authenticated_agent_id: agent_id,
                 config_version: "execution-authenticated-retry-#{unique_id}"
               )

      assert %{agent_id: ^agent_id, sweep_group_id: group_id} =
               execution_snapshot(execution_id)

      assert group_id == group.id
      assert [_host_result] = host_result_snapshots(actor, execution_id)
      assert reload_device!(actor, device.uid).is_available
    end

    test "an existing execution resolves an omitted direct group identity", %{actor: actor} do
      unique_id = Ash.UUID.generate()
      agent_id = "execution-redelivery-#{unique_id}"
      register_reporter!(actor, agent_id)

      device = reporter_device!(actor, unique_id, "execution-redelivery", false)
      group = reporter_group!(actor, unique_id, "execution-redelivery", [agent_id])
      execution_id = Ash.UUID.generate()

      assert {:ok, _} =
               ingest_report(
                 actor,
                 group.id,
                 agent_id,
                 unavailable_result(device.ip),
                 execution_id: execution_id
               )

      assert {:ok, _} =
               SweepResultsIngestor.ingest_results(
                 [available_result(device.ip)],
                 execution_id,
                 actor: actor,
                 agent_id: agent_id,
                 authenticated_agent_id: agent_id,
                 config_version: "execution-redelivery-#{unique_id}"
               )

      assert reload_device!(actor, device.uid).is_available

      assert {:ok, row} =
               DeviceAgentAvailability.get_by_device_agent(device.uid, agent_id, actor: actor)

      assert row.sweep_group_id == group.id
      assert row.metadata["sweep_resolved_group_id"] == group.id
      assert row.metadata["sweep_reporter_expectation"] == "expected"
    end
  end
end
