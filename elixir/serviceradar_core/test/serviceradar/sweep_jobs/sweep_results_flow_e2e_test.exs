defmodule ServiceRadar.SweepJobs.SweepResultsFlowE2ETest do
  use ServiceRadar.DataCase, async: false

  import Ecto.Query, only: [from: 2]
  import ServiceRadar.TestSupport.SweepResultsFixtures

  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DevicePubSub
  alias ServiceRadar.Repo
  alias ServiceRadar.SweepJobs.SweepGroup
  alias ServiceRadar.SweepJobs.SweepGroupExecution
  alias ServiceRadar.SweepJobs.SweepHostResult
  alias ServiceRadar.SweepJobs.SweepResultsIngestor

  require Ash.Query

  @moduletag :integration

  setup_all :start_sweep_core
  setup :sweep_context

  test "ingest results updates devices and execution stats", %{
    actor: actor,
    agent_id: agent_id
  } do
    unique_id = Ash.UUID.generate()
    existing_ip = unique_ip("stats-existing-#{unique_id}")
    new_ip = unique_ip("stats-new-#{unique_id}")
    partition = "default"

    {:ok, _device} =
      Device
      |> Ash.Changeset.for_create(
        :create,
        %{
          uid: "device-#{unique_id}",
          ip: existing_ip,
          hostname: "existing-#{unique_id}",
          discovery_sources: ["netbox"],
          tags: %{},
          is_available: false
        },
        actor: actor,
        actor: actor
      )
      |> Ash.create()

    {:ok, group} =
      SweepGroup
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Group #{unique_id}",
          partition: partition,
          agent_ids: []
        },
        actor: actor,
        actor: actor
      )
      |> Ash.create()

    execution_id = Ash.UUID.generate()

    results = [
      %{
        "host_ip" => existing_ip,
        "hostname" => "existing-#{unique_id}",
        "available" => true,
        "icmp_response_time_ns" => 1_200_000,
        "port_results" => [
          %{"port" => 22, "available" => true, "response_time" => 1_200_000},
          %{"port" => 443, "available" => true, "response_time" => 1_500_000}
        ],
        "last_sweep_time" => DateTime.to_iso8601(DateTime.utc_now())
      },
      %{
        "host_ip" => new_ip,
        "hostname" => "new-#{unique_id}",
        "available" => false,
        "port_results" => [],
        "error" => "timeout"
      }
    ]

    assert {:ok, stats} =
             SweepResultsIngestor.ingest_results(results, execution_id,
               actor: actor,
               sweep_group_id: group.id,
               agent_id: agent_id,
               authenticated_agent_id: agent_id,
               authenticated_partition_id: partition,
               config_version: "hash-#{unique_id}"
             )

    assert stats.hosts_total == 2
    assert stats.hosts_available == 1
    assert stats.hosts_failed == 1
    assert stats.devices_created == 0
    assert stats.devices_updated == 1

    assert {:ok, existing_device_page} =
             Device
             |> Ash.Query.filter(ip == ^existing_ip)
             |> Ash.read(actor: actor)

    [existing_device] = existing_device_page.results

    assert existing_device.is_available
    assert "sweep" in existing_device.discovery_sources
    assert "netbox" in existing_device.discovery_sources

    assert {:ok, new_device_page} =
             Device
             |> Ash.Query.filter(ip == ^new_ip)
             |> Ash.read(actor: actor)

    assert new_device_page.results == []

    assert {:ok, host_results_page} =
             SweepHostResult
             |> Ash.Query.for_read(:by_execution, %{execution_id: execution_id})
             |> Ash.read(actor: actor)

    host_results = results_from(host_results_page)

    assert length(host_results) == 2

    assert Enum.any?(host_results, fn result ->
             result.ip == existing_ip and result.status == :available and
               result.open_ports == [22, 443]
           end)

    assert Enum.any?(host_results, fn result ->
             result.ip == new_ip and result.status in [:unavailable, :error]
           end)

    assert {:ok, execution_page} =
             SweepGroupExecution
             |> Ash.Query.filter(id == ^execution_id)
             |> Ash.read(actor: actor)

    [execution] = results_from(execution_page)

    assert execution.status == :completed
    assert execution.hosts_total == 2
    assert execution.hosts_available == 1
    assert execution.hosts_failed == 1
    assert execution.sweep_group_id == group.id
    assert execution.agent_id == agent_id

    {:ok, reloaded_group} = Ash.get(SweepGroup, group.id, actor: actor)
    assert %DateTime{} = reloaded_group.last_run_at
  end

  # Composite checks find re-swept devices from the availability rows' updated_at,
  # so ingestion itself does no composite-check work, and the timestamp must be
  # the database clock of the INSERT (under the test sandbox, the test
  # transaction's now(); an application clock read would be later).
  test "ingestion enqueues no job and stamps availability updated_at inside the INSERT", %{
    actor: actor,
    agent_id: agent_id
  } do
    unique_id = Ash.UUID.generate()
    ip = unique_ip("no-composite-work-#{unique_id}")

    {:ok, device} =
      Device
      |> Ash.Changeset.for_create(
        :create,
        %{uid: "device-#{unique_id}", ip: ip, hostname: "nocw-#{unique_id}", is_available: false},
        actor: actor
      )
      |> Ash.create()

    {:ok, group} =
      SweepGroup
      |> Ash.Changeset.for_create(
        :create,
        %{name: "No composite work #{unique_id}", partition: "default", agent_ids: []},
        actor: actor
      )
      |> Ash.create()

    Phoenix.PubSub.subscribe(
      ServiceRadar.PubSub,
      DevicePubSub.invalidation_topic()
    )

    jobs_before = non_outbox_jobs()

    assert {:ok, _stats} =
             SweepResultsIngestor.ingest_results(
               [
                 %{
                   "host_ip" => ip,
                   "available" => true,
                   "icmp_response_time_ns" => 1_000_000,
                   "port_results" => [],
                   "last_sweep_time" => DateTime.to_iso8601(DateTime.utc_now())
                 }
               ],
               Ash.UUID.generate(),
               actor: actor,
               sweep_group_id: group.id,
               agent_id: agent_id,
               authenticated_agent_id: agent_id,
               authenticated_partition_id: "default"
             )

    assert non_outbox_jobs() == jobs_before

    %{rows: [[updated_at, database_now]]} =
      Repo.query!(
        """
        SELECT updated_at, now() AT TIME ZONE 'utc'
        FROM platform.device_agent_availability
        WHERE device_uid = $1 AND agent_id = $2
        """,
        [device.uid, agent_id]
      )

    assert updated_at == database_now

    # The availability transition is still published, through the resolver's outbox.
    uid = device.uid
    assert_receive {:devices_invalidated, invalidated}
    assert uid in invalidated
  end

  test "records banner grab audit summary on the sweep execution version", %{
    actor: actor,
    agent_id: agent_id
  } do
    unique_id = Ash.UUID.generate()
    ip = unique_ip("banner-audit-#{unique_id}")
    request_id = "req-banner-audit-#{unique_id}"

    {:ok, group} =
      SweepGroup
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Banner Audit #{unique_id}",
          partition: "default",
          agent_ids: []
        },
        actor: actor
      )
      |> Ash.create()

    execution_id = Ash.UUID.generate()

    assert {:ok, _stats} =
             SweepResultsIngestor.ingest_results(
               [
                 %{
                   "host_ip" => ip,
                   "hostname" => "banner-audit-#{unique_id}",
                   "available" => true,
                   "port_results" => [
                     %{"port" => 22, "available" => true, "response_time" => 1_000_000}
                   ]
                 }
               ],
               execution_id,
               actor: actor,
               sweep_group_id: group.id,
               agent_id: agent_id,
               authenticated_agent_id: agent_id,
               authenticated_partition_id: "default",
               request_id: request_id,
               banner_grab_summary: %{
                 "sweep_banner_grab_probes_total" => 12,
                 "sweep_banner_grab_matches_total" => 5,
                 "sweep_banner_grab_empty_response_total" => 2,
                 "sweep_banner_grab_errors_total" => 1,
                 "sweep_banner_grab_connection_reset_total" => 3,
                 "sweep_banner_grab_timeout_total" => "4",
                 "sweep_banner_grab_bytes_received_total" => 4096.9,
                 "attacker_controlled_blob" => String.duplicate("x", 1024)
               }
             )

    assert {:ok, execution_page} =
             SweepGroupExecution
             |> Ash.Query.filter(id == ^execution_id)
             |> Ash.read(actor: actor)

    [execution] = results_from(execution_page)

    assert execution.banner_grab_summary["probe_count"] == 12
    assert execution.banner_grab_summary["banner_match_count"] == 5
    assert execution.banner_grab_summary["empty_response_count"] == 2
    assert execution.banner_grab_summary["error_count"] == 8
    assert execution.banner_grab_summary["total_bytes_received"] == 4096
    refute Map.has_key?(execution.banner_grab_summary["counters"], "attacker_controlled_blob")

    version =
      Repo.query!(
        """
        SELECT version_action_name, version_action_inputs, request_id
        FROM platform.sweep_group_execution_versions
        WHERE version_source_id = ($1::text)::uuid
          AND version_action_name = 'record_banner_grab_phase'
        ORDER BY version_inserted_at DESC
        LIMIT 1
        """,
        [execution_id]
      )

    assert [
             [
               "record_banner_grab_phase",
               %{"banner_grab_summary" => version_summary, "request_id" => ^request_id},
               ^request_id
             ]
           ] = version.rows

    assert version_summary["probe_count"] == 12
    assert version_summary["banner_match_count"] == 5
    assert version_summary["error_count"] == 8
    refute Map.has_key?(version_summary["counters"], "attacker_controlled_blob")
  end

  test "successful ICMP or TCP evidence updates device availability when aggregate is false", %{
    actor: actor,
    agent_id: agent_id
  } do
    unique_id = Ash.UUID.generate()
    icmp_ip = unique_ip("aggregate-icmp-#{unique_id}")
    tcp_ip = unique_ip("aggregate-tcp-#{unique_id}")
    partition = "default"

    for {uid, ip} <- [{"device-icmp-#{unique_id}", icmp_ip}, {"device-tcp-#{unique_id}", tcp_ip}] do
      {:ok, _device} =
        Device
        |> Ash.Changeset.for_create(
          :create,
          %{
            uid: uid,
            ip: ip,
            hostname: uid,
            discovery_sources: ["armis"],
            is_available: false
          },
          actor: actor
        )
        |> Ash.create()
    end

    {:ok, group} =
      SweepGroup
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Aggregate Evidence #{unique_id}",
          partition: partition,
          agent_ids: []
        },
        actor: actor
      )
      |> Ash.create()

    execution_id = Ash.UUID.generate()

    assert {:ok, stats} =
             SweepResultsIngestor.ingest_results(
               [
                 %{
                   "host_ip" => icmp_ip,
                   "available" => false,
                   "icmp_status" => %{"available" => true, "round_trip" => 5_000_000},
                   "port_results" => [
                     %{"port" => 22, "available" => false, "response_time" => 0}
                   ]
                 },
                 %{
                   "host_ip" => tcp_ip,
                   "available" => false,
                   "icmp_status" => %{"available" => false, "round_trip" => 0},
                   "port_results" => [
                     %{"port" => 443, "available" => true, "response_time" => 1_000_000}
                   ]
                 }
               ],
               execution_id,
               actor: actor,
               sweep_group_id: group.id,
               agent_id: agent_id,
               authenticated_agent_id: agent_id,
               authenticated_partition_id: partition,
               config_version: "hash-aggregate-#{unique_id}"
             )

    assert stats.hosts_available == 2
    assert stats.hosts_failed == 0

    assert {:ok, device_page} =
             Device
             |> Ash.Query.filter(ip in ^[icmp_ip, tcp_ip])
             |> Ash.read(actor: actor)

    assert Enum.all?(device_page.results, & &1.is_available)

    assert {:ok, host_results_page} =
             SweepHostResult
             |> Ash.Query.for_read(:by_execution, %{execution_id: execution_id})
             |> Ash.read(actor: actor)

    assert Enum.all?(results_from(host_results_page), &(&1.status == :available))
  end

  # Every job but the merged availability resolver's transition outbox, which a decision
  # that changes a device writes in the resolving transaction.
  defp non_outbox_jobs do
    outbox = inspect(ServiceRadar.Inventory.Availability.Transitions)

    Repo.aggregate(from(job in Oban.Job, where: job.worker != ^outbox), :count)
  end
end
