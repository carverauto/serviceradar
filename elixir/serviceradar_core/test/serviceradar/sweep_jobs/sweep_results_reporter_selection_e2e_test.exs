defmodule ServiceRadar.SweepJobs.SweepResultsReporterSelectionE2ETest do
  use ServiceRadar.DataCase, async: false

  import Ecto.Query, only: [from: 2]
  import ServiceRadar.TestSupport.SweepResultsFixtures

  alias ExUnit.CaptureLog
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceAgentAvailability
  alias ServiceRadar.Repo
  alias ServiceRadar.SweepJobs.SweepGroup
  alias ServiceRadar.SweepJobs.SweepGroupExecution
  alias ServiceRadar.SweepJobs.SweepResultsIngestor

  require Ash.Query

  @moduletag :integration

  setup_all :start_sweep_core
  setup :sweep_context

  test "an All-agents group records availability from every reporting scanner", %{
    actor: actor
  } do
    unique_id = Ash.UUID.generate()
    ip = unique_ip("all-agents-#{unique_id}")
    agent_a = "agent-a-#{unique_id}"
    agent_b = "agent-b-#{unique_id}"

    {:ok, device} =
      Device
      |> Ash.Changeset.for_create(
        :create,
        %{
          uid: "device-all-agents-#{unique_id}",
          ip: ip,
          partition: "default",
          hostname: "all-agents-#{unique_id}",
          discovery_sources: ["manual"],
          is_available: false
        },
        actor: actor
      )
      |> Ash.create()

    {:ok, group} =
      SweepGroup
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "All Agents Sweep #{unique_id}",
          partition: "default",
          agent_id: nil,
          interval: "15m",
          static_targets: [ip],
          sweep_modes: ["icmp"]
        },
        actor: actor
      )
      |> Ash.create()

    exec_a = Ash.UUID.generate()
    exec_b = Ash.UUID.generate()

    host_result = %{
      "host_ip" => ip,
      "available" => true,
      "icmp_status" => %{"available" => true}
    }

    conflict_log =
      CaptureLog.capture_log(fn ->
        assert {:ok, _} =
                 SweepResultsIngestor.ingest_results(
                   [host_result],
                   exec_a,
                   actor: actor,
                   sweep_group_id: group.id,
                   agent_id: agent_a,
                   authenticated_agent_id: agent_a,
                   authenticated_partition_id: "default",
                   config_version: "all-agents-a-#{unique_id}"
                 )

        assert {:ok, _} =
                 SweepResultsIngestor.ingest_results(
                   [host_result],
                   exec_b,
                   actor: actor,
                   sweep_group_id: group.id,
                   agent_id: agent_b,
                   authenticated_agent_id: agent_b,
                   authenticated_partition_id: "default",
                   config_version: "all-agents-b-#{unique_id}"
                 )
      end)

    refute conflict_log =~ "MULTI-AGENT CONFLICT"

    {:ok, execution_page} =
      SweepGroupExecution
      |> Ash.Query.filter(sweep_group_id == ^group.id)
      |> Ash.read(actor: actor)

    executions = results_from(execution_page)

    assert MapSet.new(Enum.map(executions, & &1.agent_id)) == MapSet.new([agent_a, agent_b])
    assert Enum.all?(executions, &(&1.status == :completed))
    assert Enum.all?(executions, &(&1.hosts_available == 1))

    {:ok, daa_a} =
      DeviceAgentAvailability.get_by_device_agent(device.uid, agent_a, actor: actor)

    {:ok, daa_b} =
      DeviceAgentAvailability.get_by_device_agent(device.uid, agent_b, actor: actor)

    assert daa_a.is_available
    assert daa_a.sweep_group_id == group.id
    assert daa_a.execution_id == exec_a
    assert daa_b.is_available
    assert daa_b.sweep_group_id == group.id
    assert daa_b.execution_id == exec_b

    {:ok, canonical} = Device.get_by_uid(device.uid, false, actor: actor)
    canonical = single_result(canonical)
    assert canonical.is_available

    assert {:ok, pinned} =
             canonical
             |> Ash.Changeset.for_update(
               :set_availability_source,
               %{availability_source_agent_id: agent_a},
               actor: actor
             )
             |> Ash.update()

    assert {:ok, _} =
             SweepResultsIngestor.ingest_results(
               [host_result],
               Ash.UUID.generate(),
               actor: actor,
               sweep_group_id: group.id,
               agent_id: agent_a,
               authenticated_agent_id: agent_a,
               authenticated_partition_id: "default",
               config_version: "all-agents-a-pinned-#{unique_id}"
             )

    {:ok, after_pin} = Device.get_by_uid(pinned.uid, false, actor: actor)
    after_pin = single_result(after_pin)
    assert after_pin.is_available
    assert after_pin.availability_source_agent_id == agent_a
  end

  describe "persisted reporter expectation" do
    test "selected reporters are independent and a deselected reporter remains forensic", %{
      actor: actor
    } do
      unique_id = Ash.UUID.generate()
      agent_a = "expected-a-#{unique_id}"
      agent_b = "expected-b-#{unique_id}"
      agent_c = "unexpected-c-#{unique_id}"

      Enum.each([agent_a, agent_b, agent_c], &register_reporter!(actor, &1))

      device = reporter_device!(actor, unique_id, "independent", false)
      group = reporter_group!(actor, unique_id, "independent", [agent_a, agent_b])
      result = available_result(device.ip)

      expected_log =
        CaptureLog.capture_log(fn ->
          assert {:ok, _} = ingest_report(actor, group.id, agent_a, result)
          assert {:ok, _} = ingest_report(actor, group.id, agent_b, result)
        end)

      refute expected_log =~ "ANOMALOUS SWEEP ASSIGNMENT"
      refute expected_log =~ "MULTI-AGENT CONFLICT"

      assert {:ok, group_after_expected} = Ash.get(SweepGroup, group.id, actor: actor)
      assert group_after_expected.last_run_at

      historical_last_run = ~U[2020-01-02 03:04:05Z]

      {1, _} =
        Repo.update_all(
          from(g in SweepGroup, where: g.id == ^group.id),
          set: [last_run_at: historical_last_run]
        )

      unexpected_log =
        CaptureLog.capture_log(fn ->
          assert {:ok, _} = ingest_report(actor, group.id, agent_c, result)
        end)

      assert unexpected_log =~ "ANOMALOUS SWEEP ASSIGNMENT"
      assert unexpected_log =~ group.id
      assert unexpected_log =~ agent_c

      assert {:ok, group_after_unexpected} = Ash.get(SweepGroup, group.id, actor: actor)
      assert group_after_unexpected.last_run_at == historical_last_run

      {:ok, execution_page} =
        SweepGroupExecution
        |> Ash.Query.filter(sweep_group_id == ^group.id)
        |> Ash.read(actor: actor)

      assert MapSet.new(Enum.map(results_from(execution_page), & &1.agent_id)) ==
               MapSet.new([agent_a, agent_b, agent_c])

      assert {:ok, forensic_row} =
               DeviceAgentAvailability.get_by_device_agent(device.uid, agent_c, actor: actor)

      assert forensic_row.is_available
      assert forensic_row.sweep_group_id == group.id
      assert forensic_row.metadata["sweep_reporter_expectation"] == "unexpected"
      assert forensic_row.metadata["sweep_resolved_group_id"] == group.id
    end

    test "an unexpected reporter cannot make a newly discovered device canonically available", %{
      actor: actor
    } do
      unique_id = Ash.UUID.generate()
      expected_agent = "expected-discovery-#{unique_id}"
      unexpected_agent = "unexpected-discovery-#{unique_id}"
      Enum.each([expected_agent, unexpected_agent], &register_reporter!(actor, &1))

      ip = unique_ip("unexpected-discovery-#{unique_id}")

      group =
        reporter_group!(actor, unique_id, "unexpected-discovery", [expected_agent], %{
          static_targets: [ip]
        })

      assert {:ok, _} =
               ingest_report(actor, group.id, unexpected_agent, available_result(ip))

      assert {:ok, device_page} =
               Device
               |> Ash.Query.filter(ip == ^ip and partition == "default")
               |> Ash.read(actor: actor)

      [device] = results_from(device_page)
      refute device.is_available

      assert {:ok, forensic_row} =
               DeviceAgentAvailability.get_by_device_agent(device.uid, unexpected_agent,
                 actor: actor
               )

      assert forensic_row.is_available
      assert forensic_row.metadata["sweep_reporter_expectation"] == "unexpected"
    end

    test "All accepts an authenticated reporter while unattributed reporters fail closed", %{
      actor: actor
    } do
      unique_id = Ash.UUID.generate()
      all_agent_id = "unregistered-partition-reporter-#{unique_id}"
      selected_agent_id = "selected-reporter-#{unique_id}"
      register_reporter!(actor, selected_agent_id)

      all_device = reporter_device!(actor, unique_id, "all-authenticated", false)
      all_group = reporter_group!(actor, unique_id, "all-authenticated", [])

      assert {:ok, _} =
               ingest_report(actor, all_group.id, all_agent_id, available_result(all_device.ip))

      assert reload_device!(actor, all_device.uid).is_available

      assert {:ok, all_row} =
               DeviceAgentAvailability.get_by_device_agent(all_device.uid, all_agent_id,
                 actor: actor
               )

      assert all_row.metadata["sweep_reporter_expectation"] == "expected"

      unknown_device =
        reporter_device!(actor, unique_id, "headerless", false,
          availability_source_agent_id: selected_agent_id
        )

      selected_group = reporter_group!(actor, unique_id, "headerless", [selected_agent_id])

      assert {:error, :conflicting_execution_reporter} =
               SweepResultsIngestor.ingest_results(
                 [available_result(unknown_device.ip)],
                 Ash.UUID.generate(),
                 actor: actor,
                 sweep_group_id: selected_group.id,
                 agent_id: selected_agent_id,
                 config_version: "headerless-#{unique_id}"
               )

      refute reload_device!(actor, unknown_device.uid).is_available

      assert {:ok, unknown_row} =
               DeviceAgentAvailability.get_by_device_agent(unknown_device.uid, selected_agent_id,
                 actor: actor
               )

      assert unknown_row.metadata["sweep_reporter_expectation"] == "unknown"
      assert unknown_row.metadata["sweep_resolved_group_id"] == selected_group.id

      blank_device = reporter_device!(actor, unique_id, "blank-auth", false)

      assert {:error, :conflicting_execution_reporter} =
               SweepResultsIngestor.ingest_results(
                 [available_result(blank_device.ip)],
                 Ash.UUID.generate(),
                 actor: actor,
                 sweep_group_id: selected_group.id,
                 agent_id: selected_agent_id,
                 authenticated_agent_id: "  ",
                 config_version: "blank-auth-#{unique_id}"
               )

      refute reload_device!(actor, blank_device.uid).is_available

      assert {:ok, blank_row} =
               DeviceAgentAvailability.get_by_device_agent(blank_device.uid, selected_agent_id,
                 actor: actor
               )

      assert blank_row.metadata["sweep_reporter_expectation"] == "unknown"

      assert {:ok, selected_group_after_unknown} =
               Ash.get(SweepGroup, selected_group.id, actor: actor)

      assert is_nil(selected_group_after_unknown.last_run_at)
    end

    test "All keeps a cross-partition authenticated reporter forensic-only", %{actor: actor} do
      unique_id = Ash.UUID.generate()
      reporter_agent_id = "cross-partition-all-reporter-#{unique_id}"

      device = reporter_device!(actor, unique_id, "cross-partition-all", false)
      group = reporter_group!(actor, unique_id, "cross-partition-all", [])

      log =
        CaptureLog.capture_log(fn ->
          assert {:ok, _} =
                   ingest_report(
                     actor,
                     group.id,
                     reporter_agent_id,
                     available_result(device.ip),
                     authenticated_partition_id: "other-partition"
                   )
        end)

      assert log =~ "ANOMALOUS SWEEP ASSIGNMENT"
      assert log =~ group.id
      assert log =~ reporter_agent_id
      refute reload_device!(actor, device.uid).is_available

      assert {:ok, forensic_row} =
               DeviceAgentAvailability.get_by_device_agent(device.uid, reporter_agent_id,
                 actor: actor
               )

      assert forensic_row.is_available
      assert forensic_row.sweep_group_id == group.id
      assert forensic_row.metadata["sweep_reporter_expectation"] == "unexpected"
      assert forensic_row.metadata["sweep_resolved_group_id"] == group.id

      assert {:ok, group_after_report} = Ash.get(SweepGroup, group.id, actor: actor)
      assert is_nil(group_after_report.last_run_at)
    end

    test "All keeps reporters without a canonical authenticated partition forensic-only", %{
      actor: actor
    } do
      unique_id = Ash.UUID.generate()
      group = reporter_group!(actor, unique_id, "missing-authenticated-partition", [])

      for {suffix, partition_opts} <- [
            {"missing", []},
            {"blank", [authenticated_partition_id: "  "]}
          ] do
        reporter_agent_id = "#{suffix}-partition-all-reporter-#{unique_id}"
        device = reporter_device!(actor, unique_id, "#{suffix}-partition-all", false)
        execution_id = Ash.UUID.generate()

        opts =
          Keyword.merge(
            [
              actor: actor,
              sweep_group_id: group.id,
              agent_id: reporter_agent_id,
              authenticated_agent_id: reporter_agent_id,
              config_version: "#{suffix}-partition-#{unique_id}"
            ],
            partition_opts
          )

        assert {:ok, _} =
                 SweepResultsIngestor.ingest_results(
                   [available_result(device.ip)],
                   execution_id,
                   opts
                 )

        refute reload_device!(actor, device.uid).is_available

        assert {:ok, forensic_row} =
                 DeviceAgentAvailability.get_by_device_agent(device.uid, reporter_agent_id,
                   actor: actor
                 )

        assert forensic_row.is_available
        assert forensic_row.metadata["sweep_reporter_expectation"] == "unknown"
        assert forensic_row.metadata["sweep_resolved_group_id"] == group.id
      end

      assert {:ok, group_after_reports} = Ash.get(SweepGroup, group.id, actor: actor)
      assert is_nil(group_after_reports.last_run_at)
    end
  end
end
