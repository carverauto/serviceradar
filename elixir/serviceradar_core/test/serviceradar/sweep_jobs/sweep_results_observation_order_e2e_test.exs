defmodule ServiceRadar.SweepJobs.SweepResultsObservationOrderE2ETest do
  use ServiceRadar.DataCase, async: false

  import ServiceRadar.TestSupport.SweepResultsFixtures

  alias ServiceRadar.Inventory.DeviceAgentAvailability
  alias ServiceRadar.Repo

  @moduletag :integration

  setup_all :start_sweep_core
  setup :sweep_context

  describe "persisted reporter expectation" do
    test "an unexpected positive cannot block later expected failures", %{actor: actor} do
      unique_id = Ash.UUID.generate()
      expected_agent = "expected-failure-#{unique_id}"
      unexpected_agent = "unexpected-positive-#{unique_id}"

      Enum.each([expected_agent, unexpected_agent], &register_reporter!(actor, &1))

      device = reporter_device!(actor, unique_id, "unexpected-positive", true)
      group = reporter_group!(actor, unique_id, "unexpected-positive", [expected_agent])

      assert {:ok, _} =
               ingest_report(
                 actor,
                 group.id,
                 unexpected_agent,
                 available_result(device.ip)
               )

      assert {:ok, unexpected_row} =
               DeviceAgentAvailability.get_by_device_agent(device.uid, unexpected_agent,
                 actor: actor
               )

      assert unexpected_row.is_available
      assert unexpected_row.metadata["sweep_reporter_expectation"] == "unexpected"

      failed_result = unavailable_result(device.ip)

      assert {:ok, _} = ingest_report(actor, group.id, expected_agent, failed_result)
      assert {:ok, _} = ingest_report(actor, group.id, expected_agent, failed_result)

      refute reload_device!(actor, device.uid).is_available
    end

    test "an explicitly configured source wins even when it is outside the assignment", %{
      actor: actor
    } do
      unique_id = Ash.UUID.generate()
      selected_agent = "selected-#{unique_id}"
      configured_agent = "configured-outside-#{unique_id}"

      Enum.each([selected_agent, configured_agent], &register_reporter!(actor, &1))

      device =
        reporter_device!(actor, unique_id, "configured-source", false,
          availability_source_agent_id: configured_agent
        )

      group = reporter_group!(actor, unique_id, "configured-source", [selected_agent])

      assert {:ok, _} =
               ingest_report(actor, group.id, configured_agent, available_result(device.ip))

      assert reload_device!(actor, device.uid).is_available

      assert {:ok, configured_row} =
               DeviceAgentAvailability.get_by_device_agent(device.uid, configured_agent,
                 actor: actor
               )

      assert configured_row.metadata["sweep_reporter_expectation"] == "unexpected"

      assert {:ok, _} =
               ingest_report(actor, group.id, selected_agent, unavailable_result(device.ip))

      assert {:ok, _} =
               ingest_report(actor, group.id, selected_agent, unavailable_result(device.ip))

      assert reload_device!(actor, device.uid).is_available
    end

    test "an older unexpected result cannot replace a newer expected observation", %{
      actor: actor
    } do
      unique_id = Ash.UUID.generate()
      original_agent = "fresh-original-#{unique_id}"
      replacement_agent = "fresh-replacement-#{unique_id}"
      Enum.each([original_agent, replacement_agent], &register_reporter!(actor, &1))

      device = reporter_device!(actor, unique_id, "freshness", false)
      group = reporter_group!(actor, unique_id, "freshness", [original_agent])
      newer = DateTime.truncate(DateTime.utc_now(), :microsecond)
      older = DateTime.shift(newer, hour: -1)

      assert {:ok, _} =
               ingest_report(
                 actor,
                 group.id,
                 original_agent,
                 available_result(device.ip, newer)
               )

      assert {:ok, group} =
               group
               |> Ash.Changeset.for_update(:update, %{agent_ids: [replacement_agent]},
                 actor: actor
               )
               |> Ash.update(actor: actor)

      assert {:ok, _} =
               ingest_report(
                 actor,
                 group.id,
                 original_agent,
                 unavailable_result(device.ip, older)
               )

      assert {:ok, row} =
               DeviceAgentAvailability.get_by_device_agent(device.uid, original_agent,
                 actor: actor
               )

      assert row.checked_at == newer
      assert row.is_available
      assert row.metadata["sweep_reporter_expectation"] == "expected"
    end

    test "an older expected positive cannot change canonical state or emit recovery", %{
      actor: actor
    } do
      unique_id = Ash.UUID.generate()
      agent_id = "stale-expected-#{unique_id}"
      register_reporter!(actor, agent_id)

      device = reporter_device!(actor, unique_id, "stale-expected", true)

      group =
        reporter_group!(actor, unique_id, "stale-expected", [agent_id], %{
          emit_availability_events: true
        })

      newer = DateTime.utc_now() |> DateTime.shift(second: 30) |> DateTime.truncate(:microsecond)
      older = DateTime.shift(newer, hour: -1)

      assert {:ok, _} =
               ingest_report(actor, group.id, agent_id, unavailable_result(device.ip, newer))

      assert {:ok, _} =
               ingest_report(actor, group.id, agent_id, unavailable_result(device.ip, newer))

      before_stale = reload_device!(actor, device.uid)
      refute before_stale.is_available
      assert before_stale.metadata["sweep_consecutive_failures"] == 2

      stale_execution_id = Ash.UUID.generate()

      assert {:ok, _} =
               ingest_report(actor, group.id, agent_id, available_result(device.ip, older),
                 execution_id: stale_execution_id
               )

      assert {:ok, row} =
               DeviceAgentAvailability.get_by_device_agent(device.uid, agent_id, actor: actor)

      assert row.checked_at == newer
      refute row.is_available
      assert row.metadata["sweep_reporter_expectation"] == "expected"

      after_stale = reload_device!(actor, device.uid)
      refute after_stale.is_available
      assert after_stale.metadata["sweep_consecutive_failures"] == 2

      assert after_stale.metadata["sweep_last_available_at"] ==
               before_stale.metadata["sweep_last_available_at"]

      assert %{rows: [[0]]} =
               Repo.query!(
                 "SELECT count(*) FROM logs WHERE (attributes::jsonb)->>'execution_id' = $1",
                 [stale_execution_id]
               )
    end

    test "an older configured-source positive cannot change canonical state or emit recovery", %{
      actor: actor
    } do
      unique_id = Ash.UUID.generate()
      selected_agent = "stale-selected-#{unique_id}"
      configured_agent = "stale-configured-#{unique_id}"
      Enum.each([selected_agent, configured_agent], &register_reporter!(actor, &1))

      device =
        reporter_device!(actor, unique_id, "stale-configured", true,
          availability_source_agent_id: configured_agent
        )

      group =
        reporter_group!(actor, unique_id, "stale-configured", [selected_agent], %{
          emit_availability_events: true
        })

      newer = DateTime.utc_now() |> DateTime.shift(second: 30) |> DateTime.truncate(:microsecond)
      older = DateTime.shift(newer, hour: -1)

      assert {:ok, _} =
               ingest_report(
                 actor,
                 group.id,
                 configured_agent,
                 unavailable_result(device.ip, newer)
               )

      assert {:ok, _} =
               ingest_report(
                 actor,
                 group.id,
                 configured_agent,
                 unavailable_result(device.ip, newer)
               )

      before_stale = reload_device!(actor, device.uid)
      refute before_stale.is_available
      assert before_stale.metadata["sweep_consecutive_failures"] == 2

      stale_execution_id = Ash.UUID.generate()

      assert {:ok, _} =
               ingest_report(
                 actor,
                 group.id,
                 configured_agent,
                 available_result(device.ip, older),
                 execution_id: stale_execution_id
               )

      assert {:ok, row} =
               DeviceAgentAvailability.get_by_device_agent(device.uid, configured_agent,
                 actor: actor
               )

      assert row.checked_at == newer
      refute row.is_available
      assert row.metadata["sweep_reporter_expectation"] == "unexpected"

      after_stale = reload_device!(actor, device.uid)
      refute after_stale.is_available
      assert after_stale.metadata["sweep_consecutive_failures"] == 2

      assert after_stale.metadata["sweep_last_available_at"] ==
               before_stale.metadata["sweep_last_available_at"]

      assert %{rows: [[0]]} =
               Repo.query!(
                 "SELECT count(*) FROM logs WHERE (attributes::jsonb)->>'execution_id' = $1",
                 [stale_execution_id]
               )
    end
  end
end
