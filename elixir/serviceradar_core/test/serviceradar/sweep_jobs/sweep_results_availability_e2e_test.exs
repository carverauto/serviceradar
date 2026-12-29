defmodule ServiceRadar.SweepJobs.SweepResultsAvailabilityE2ETest do
  use ServiceRadar.DataCase, async: false

  import ServiceRadar.TestSupport.SweepResultsFixtures

  alias ServiceRadar.Identity.DeviceAliasState
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceAgentAvailability
  alias ServiceRadar.Repo
  alias ServiceRadar.SweepJobs.SweepGroup
  alias ServiceRadar.SweepJobs.SweepResultsIngestor

  @moduletag :integration

  setup_all :start_sweep_core
  setup :sweep_context

  test "ingest results records per-agent availability and honors selected canonical source", %{
    actor: actor
  } do
    unique_id = Ash.UUID.generate()
    ip = unique_ip("per-agent-#{unique_id}")
    primary_agent_id = "agent-primary-#{unique_id}"
    secondary_agent_id = "agent-secondary-#{unique_id}"

    {:ok, _primary_agent} =
      Agent
      |> Ash.Changeset.for_create(:register, %{uid: primary_agent_id, name: "Primary"},
        actor: actor
      )
      |> Ash.create(actor: actor)

    {:ok, _secondary_agent} =
      Agent
      |> Ash.Changeset.for_create(:register, %{uid: secondary_agent_id, name: "Secondary"},
        actor: actor
      )
      |> Ash.create(actor: actor)

    {:ok, group} =
      SweepGroup
      |> Ash.Changeset.for_create(
        :create,
        %{name: "Per Agent #{unique_id}", partition: "default"},
        actor: actor
      )
      |> Ash.create()

    {:ok, _device} =
      Device
      |> Ash.Changeset.for_create(
        :create,
        %{
          uid: "device-per-agent-#{unique_id}",
          ip: ip,
          hostname: "per-agent-#{unique_id}",
          discovery_sources: ["armis"],
          is_available: false,
          availability_source_agent_id: primary_agent_id
        },
        actor: actor
      )
      |> Ash.create()

    secondary_execution_id = Ash.UUID.generate()

    assert {:ok, _stats} =
             SweepResultsIngestor.ingest_results(
               [
                 %{
                   "host_ip" => ip,
                   "available" => true,
                   "icmp_response_time_ns" => 6_000_000,
                   "port_results" => [%{"port" => 80, "available" => true}]
                 }
               ],
               secondary_execution_id,
               actor: actor,
               sweep_group_id: group.id,
               agent_id: secondary_agent_id,
               authenticated_agent_id: secondary_agent_id,
               authenticated_partition_id: "default",
               config_version: "secondary-#{unique_id}"
             )

    {:ok, device_after_secondary} = Device.get_by_ip(ip, false, actor: actor)
    device_after_secondary = single_result(device_after_secondary)

    refute device_after_secondary.is_available

    {:ok, secondary_row} =
      DeviceAgentAvailability.get_by_device_agent(
        device_after_secondary.uid,
        secondary_agent_id,
        actor: actor
      )

    assert secondary_row.is_available
    assert secondary_row.agent_name == "Secondary"
    assert elem(secondary_row.checked_at.microsecond, 1) == 6
    assert secondary_row.response_time_ms == 6
    assert secondary_row.open_ports == [80]

    primary_execution_id = Ash.UUID.generate()

    assert {:ok, _stats} =
             SweepResultsIngestor.ingest_results(
               [
                 %{
                   "host_ip" => ip,
                   "available" => true,
                   "icmp_response_time_ns" => 4_000_000,
                   "port_results" => []
                 }
               ],
               primary_execution_id,
               actor: actor,
               sweep_group_id: group.id,
               agent_id: primary_agent_id,
               authenticated_agent_id: primary_agent_id,
               authenticated_partition_id: "default",
               config_version: "primary-#{unique_id}"
             )

    {:ok, device_after_primary} = Device.get_by_ip(ip, false, actor: actor)
    device_after_primary = single_result(device_after_primary)

    assert device_after_primary.is_available

    {:ok, primary_row} =
      DeviceAgentAvailability.get_by_device_agent(device_after_primary.uid, primary_agent_id,
        actor: actor
      )

    assert primary_row.is_available
    assert primary_row.agent_name == "Primary"
    assert primary_row.response_time_ms == 4
  end

  test "failed sweeps mark canonical availability unavailable despite non-sweep last_seen_time",
       %{
         actor: actor,
         agent_id: agent_id
       } do
    unique_id = Ash.UUID.generate()
    ip = unique_ip("canonical-unavailable-#{unique_id}")
    device_uid = "device-canonical-unavailable-#{unique_id}"

    {:ok, _device} =
      Device
      |> Ash.Changeset.for_create(
        :create,
        %{
          uid: device_uid,
          ip: ip,
          hostname: "canonical-unavailable-#{unique_id}",
          discovery_sources: ["armis"],
          is_available: true,
          last_seen_time: ~U[2100-01-01 00:00:00Z],
          metadata: %{}
        },
        actor: actor
      )
      |> Ash.create()

    {:ok, group} =
      SweepGroup
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Canonical Unavailable #{unique_id}",
          partition: "default",
          agent_ids: [],
          interval: "1h"
        },
        actor: actor
      )
      |> Ash.create()

    failed_result = %{
      "host_ip" => ip,
      "available" => false,
      "port_results" => [],
      "icmp_status" => %{"available" => false}
    }

    assert {:ok, _stats} =
             SweepResultsIngestor.ingest_results([failed_result], Ash.UUID.generate(),
               actor: actor,
               sweep_group_id: group.id,
               agent_id: agent_id,
               authenticated_agent_id: agent_id,
               authenticated_partition_id: "default",
               config_version: "first-failure-#{unique_id}"
             )

    {:ok, after_first_failure} = Device.get_by_ip(ip, false, actor: actor)
    after_first_failure = single_result(after_first_failure)

    # One failure is below the confirmation threshold: the merged state is not unavailable.
    refute device_availability_state(device_uid) == "unavailable"
    assert after_first_failure.metadata["sweep_consecutive_failures"] == 1

    assert {:ok, _stats} =
             SweepResultsIngestor.ingest_results([failed_result], Ash.UUID.generate(),
               actor: actor,
               sweep_group_id: group.id,
               agent_id: agent_id,
               authenticated_agent_id: agent_id,
               authenticated_partition_id: "default",
               config_version: "second-failure-#{unique_id}"
             )

    {:ok, after_second_failure} = Device.get_by_ip(ip, false, actor: actor)
    after_second_failure = single_result(after_second_failure)

    refute after_second_failure.is_available
    assert device_availability_state(device_uid) == "unavailable"
    assert after_second_failure.metadata["sweep_consecutive_failures"] == 2

    {:ok, agent_row} =
      DeviceAgentAvailability.get_by_device_agent(device_uid, agent_id, actor: actor)

    refute agent_row.is_available
  end

  test "recent sweep success still wins over concurrent failed sweeps within interval", %{
    actor: actor
  } do
    unique_id = Ash.UUID.generate()
    ip = unique_ip("available-wins-#{unique_id}")
    primary_agent_id = "agent-available-wins-primary-#{unique_id}"
    secondary_agent_id = "agent-available-wins-secondary-#{unique_id}"

    {:ok, _device} =
      Device
      |> Ash.Changeset.for_create(
        :create,
        %{
          uid: "device-available-wins-#{unique_id}",
          ip: ip,
          hostname: "available-wins-#{unique_id}",
          discovery_sources: ["sweep"],
          is_available: false,
          availability_source_agent_id: primary_agent_id,
          metadata: %{}
        },
        actor: actor
      )
      |> Ash.create()

    {:ok, group} =
      SweepGroup
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Available Wins #{unique_id}",
          partition: "default",
          interval: "1h"
        },
        actor: actor
      )
      |> Ash.create()

    assert {:ok, _stats} =
             SweepResultsIngestor.ingest_results(
               [%{"host_ip" => ip, "available" => true, "port_results" => []}],
               Ash.UUID.generate(),
               actor: actor,
               sweep_group_id: group.id,
               agent_id: primary_agent_id,
               authenticated_agent_id: primary_agent_id,
               authenticated_partition_id: "default",
               config_version: "available-#{unique_id}"
             )

    failed_result = %{
      "host_ip" => ip,
      "available" => false,
      "port_results" => [],
      "icmp_status" => %{"available" => false}
    }

    for attempt <- 1..2 do
      assert {:ok, _stats} =
               SweepResultsIngestor.ingest_results([failed_result], Ash.UUID.generate(),
                 actor: actor,
                 sweep_group_id: group.id,
                 agent_id: secondary_agent_id,
                 authenticated_agent_id: secondary_agent_id,
                 authenticated_partition_id: "default",
                 config_version: "failed-#{attempt}-#{unique_id}"
               )
    end

    {:ok, device_after_failures} = Device.get_by_ip(ip, false, actor: actor)
    device_after_failures = single_result(device_after_failures)

    assert device_after_failures.is_available
    assert device_after_failures.metadata["sweep_consecutive_failures"] == 0
    assert is_binary(device_after_failures.metadata["sweep_last_available_at"])
  end

  test "per-agent availability prevents unreachable aliases from marking canonical device unavailable",
       %{
         actor: actor
       } do
    unique_id = Ash.UUID.generate()
    private_ip = unique_ip("per-agent-private-#{unique_id}")
    public_ip = unique_ip("per-agent-public-#{unique_id}")
    device_uid = "device-per-agent-availability-#{unique_id}"
    reachable_agent_id = "agent-reachable-#{unique_id}"
    unreachable_agent_id = "agent-unreachable-#{unique_id}"

    {:ok, _device} =
      Device
      |> Ash.Changeset.for_create(
        :create,
        %{
          uid: device_uid,
          ip: private_ip,
          hostname: "per-agent-availability-#{unique_id}",
          discovery_sources: ["sweep"],
          is_available: false,
          availability_source_agent_id: reachable_agent_id,
          metadata: %{}
        },
        actor: actor
      )
      |> Ash.create()

    {:ok, alias_state} =
      DeviceAliasState.create_detected(
        %{
          device_id: device_uid,
          partition: "default",
          alias_type: :ip,
          alias_value: public_ip,
          metadata: %{}
        },
        actor: actor
      )

    assert {:ok, _confirmed_alias} =
             DeviceAliasState.record_sighting(alias_state, %{confirm_threshold: 1}, actor: actor)

    {:ok, group} =
      SweepGroup
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Per-Agent Availability #{unique_id}",
          partition: "default",
          interval: "15m"
        },
        actor: actor
      )
      |> Ash.create()

    assert {:ok, _stats} =
             SweepResultsIngestor.ingest_results(
               [%{"host_ip" => private_ip, "available" => true, "port_results" => []}],
               Ash.UUID.generate(),
               actor: actor,
               sweep_group_id: group.id,
               agent_id: reachable_agent_id,
               authenticated_agent_id: reachable_agent_id,
               authenticated_partition_id: "default",
               config_version: "available-#{unique_id}"
             )

    failed_result = %{
      "host_ip" => public_ip,
      "available" => false,
      "port_results" => [],
      "icmp_status" => %{"available" => false}
    }

    for attempt <- 1..2 do
      assert {:ok, _stats} =
               SweepResultsIngestor.ingest_results([failed_result], Ash.UUID.generate(),
                 actor: actor,
                 sweep_group_id: group.id,
                 agent_id: unreachable_agent_id,
                 authenticated_agent_id: unreachable_agent_id,
                 authenticated_partition_id: "default",
                 config_version: "failed-alias-#{attempt}-#{unique_id}"
               )
    end

    {:ok, device_after_failures} = Device.get_by_ip(private_ip, false, actor: actor)
    device_after_failures = single_result(device_after_failures)

    assert device_after_failures.is_available
    assert device_after_failures.metadata["sweep_consecutive_failures"] == 0

    {:ok, reachable_row} =
      DeviceAgentAvailability.get_by_device_agent(device_uid, reachable_agent_id, actor: actor)

    {:ok, unreachable_row} =
      DeviceAgentAvailability.get_by_device_agent(device_uid, unreachable_agent_id, actor: actor)

    assert reachable_row.is_available
    refute unreachable_row.is_available
  end

  defp device_availability_state(uid) do
    %{rows: [[state]]} =
      Repo.query!("SELECT availability_state FROM platform.ocsf_devices WHERE uid = $1", [uid])

    state
  end
end
