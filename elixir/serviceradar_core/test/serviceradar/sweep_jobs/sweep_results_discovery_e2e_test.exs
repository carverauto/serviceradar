defmodule ServiceRadar.SweepJobs.SweepResultsDiscoveryE2ETest do
  use ServiceRadar.DataCase, async: false

  import ServiceRadar.TestSupport.SweepResultsFixtures

  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Repo
  alias ServiceRadar.SweepJobs.SweepGroup
  alias ServiceRadar.SweepJobs.SweepHostResult
  alias ServiceRadar.SweepJobs.SweepResultsIngestor

  require Ash.Query

  @moduletag :integration

  setup_all :start_sweep_core
  setup :sweep_context

  test "ingest results creates provisional devices for available unknown sweep hosts", %{
    actor: actor,
    agent_id: agent_id
  } do
    unique_id = Ash.UUID.generate()
    new_ip = unique_ip("create-#{unique_id}")
    partition = "default"

    {:ok, group} =
      SweepGroup
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Sweep Create #{unique_id}",
          partition: partition,
          agent_ids: [],
          static_targets: [new_ip]
        },
        actor: actor,
        actor: actor
      )
      |> Ash.create()

    execution_id = Ash.UUID.generate()

    results = [
      %{
        "host_ip" => new_ip,
        "hostname" => "mikrotik-#{unique_id}",
        "available" => true,
        "icmp_response_time_ns" => 2_000_000,
        "port_results" => [
          %{"port" => 8291, "available" => true, "response_time" => 2_000_000}
        ]
      }
    ]

    assert {:ok, stats} =
             SweepResultsIngestor.ingest_results(results, execution_id,
               actor: actor,
               sweep_group_id: group.id,
               agent_id: agent_id,
               authenticated_agent_id: agent_id,
               authenticated_partition_id: partition,
               config_version: "hash-create-#{unique_id}"
             )

    assert stats.hosts_total == 1
    assert stats.hosts_available == 1
    assert stats.hosts_failed == 0
    assert stats.devices_created == 1
    assert stats.devices_updated == 0

    assert {:ok, device_page} =
             Device
             |> Ash.Query.filter(ip == ^new_ip)
             |> Ash.read(actor: actor)

    [device] = device_page.results

    assert device.hostname == "mikrotik-#{unique_id}"
    assert device.is_available
    assert "sweep" in device.discovery_sources
    assert device.metadata["identity_state"] == "provisional"
    assert device.metadata["identity_source"] == "sweep_ip_seed"

    assert {:ok, host_result_page} =
             SweepHostResult
             |> Ash.Query.for_read(:by_execution, %{execution_id: execution_id})
             |> Ash.read(actor: actor)

    [host_result] = results_from(host_result_page)

    assert host_result.ip == new_ip
    assert host_result.status == :available
    assert host_result.device_id == device.uid
    assert host_result.open_ports == [8291]
  end

  test "ingest results updates only the sweep group's partition copy of an IP", %{
    actor: actor,
    agent_id: agent_id
  } do
    unique_id = Ash.UUID.generate()
    ip = "203.0.113.236"
    isolation_partition = "lab-#{unique_id}"

    {:ok, monitoring} =
      Device
      |> Ash.Changeset.for_create(
        :create,
        %{
          uid: "device-monitoring-#{unique_id}",
          ip: ip,
          partition: "default",
          hostname: "monitoring-#{unique_id}",
          discovery_sources: ["sweep"],
          is_available: true
        },
        actor: actor
      )
      |> Ash.create()

    {:ok, isolation} =
      Device
      |> Ash.Changeset.for_create(
        :create,
        %{
          uid: "device-isolation-#{unique_id}",
          ip: ip,
          partition: isolation_partition,
          hostname: "isolation-#{unique_id}",
          discovery_sources: ["manual"],
          is_available: true
        },
        actor: actor
      )
      |> Ash.create()

    {:ok, group} =
      SweepGroup
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Isolation Sweep #{unique_id}",
          partition: isolation_partition,
          agent_ids: [],
          interval: "15m",
          static_targets: [ip]
        },
        actor: actor
      )
      |> Ash.create()

    # Marking a device unavailable requires @unavailable_threshold (2) consecutive
    # failed sweeps; one failure only increments the counter. Sweep twice so this
    # test asserts partition isolation rather than tripping over hysteresis.
    for attempt <- 1..2 do
      assert {:ok, _stats} =
               SweepResultsIngestor.ingest_results(
                 [
                   %{
                     "host_ip" => ip,
                     "available" => false,
                     "icmp_status" => %{"available" => false}
                   }
                 ],
                 Ash.UUID.generate(),
                 actor: actor,
                 sweep_group_id: group.id,
                 agent_id: agent_id,
                 authenticated_agent_id: agent_id,
                 authenticated_partition_id: isolation_partition,
                 config_version: "hash-isolation-#{attempt}-#{unique_id}"
               )
    end

    {:ok, monitoring_after} = Device.get_by_uid(monitoring.uid, false, actor: actor)
    {:ok, isolation_after} = Device.get_by_uid(isolation.uid, false, actor: actor)

    assert monitoring_after.is_available
    refute isolation_after.is_available
  end

  describe "device discovery scope" do
    test "a device-query group records an answering unknown host without seeding a device", %{
      actor: actor,
      agent_id: agent_id
    } do
      unique_id = Ash.UUID.generate()
      ip = doc_ip("query-only-#{unique_id}", "198.51.100")

      # The query's device was deleted or moved: nothing holds the address any more.
      group =
        reporter_group!(actor, unique_id, "query-only", [], %{
          target_query: "in:devices tags.discovery_scope:#{unique_id}"
        })

      execution_id = Ash.UUID.generate()

      assert {:ok, stats} =
               ingest_report(actor, group.id, agent_id, available_result(ip),
                 execution_id: execution_id
               )

      assert {stats.devices_created, stats.hosts_total, stats.hosts_available} == {0, 1, 1}
      assert devices_at(actor, ip) == []

      assert [%{ip: ^ip, status: :available, device_id: nil}] =
               host_result_snapshots(actor, execution_id)
    end

    test "a static CIDR group seeds an answering host inside its range", %{
      actor: actor,
      agent_id: agent_id
    } do
      unique_id = Ash.UUID.generate()
      ip = doc_ip("cidr-#{unique_id}", "198.51.100")

      group =
        reporter_group!(actor, unique_id, "cidr", [], %{static_targets: ["198.51.100.0/24"]})

      assert {:ok, stats} = ingest_report(actor, group.id, agent_id, available_result(ip))
      assert stats.devices_created == 1

      assert [device] = devices_at(actor, ip)
      assert device.metadata["identity_source"] == "sweep_ip_seed"
    end

    test "a mixed group seeds only the hosts inside its static targets", %{
      actor: actor,
      agent_id: agent_id
    } do
      unique_id = Ash.UUID.generate()
      inside_ip = doc_ip("mixed-inside-#{unique_id}", "198.51.100")
      outside_ip = doc_ip("mixed-outside-#{unique_id}", "203.0.113")

      group =
        reporter_group!(actor, unique_id, "mixed", [], %{
          static_targets: ["198.51.100.0/24"],
          target_query: "in:devices tags.discovery_scope:#{unique_id}"
        })

      execution_id = Ash.UUID.generate()

      assert {:ok, stats} =
               SweepResultsIngestor.ingest_results(
                 [available_result(inside_ip), available_result(outside_ip)],
                 execution_id,
                 actor: actor,
                 sweep_group_id: group.id,
                 agent_id: agent_id,
                 authenticated_agent_id: agent_id,
                 authenticated_partition_id: "default",
                 config_version: "discovery-scope-mixed-#{unique_id}"
               )

      assert {stats.devices_created, stats.hosts_available} == {1, 2}
      assert [_seeded] = devices_at(actor, inside_ip)
      assert devices_at(actor, outside_ip) == []

      assert %{^outside_ip => nil} =
               actor
               |> host_result_snapshots(execution_id)
               |> Map.new(&{&1.ip, &1.device_id})
    end

    test "a group with discovery off seeds nothing, even inside its static targets", %{
      actor: actor,
      agent_id: agent_id
    } do
      unique_id = Ash.UUID.generate()
      ip = doc_ip("off-#{unique_id}", "198.51.100")

      group =
        reporter_group!(actor, unique_id, "discovery-off", [], %{
          static_targets: ["198.51.100.0/24"],
          discover_new_devices: false
        })

      execution_id = Ash.UUID.generate()

      assert {:ok, stats} =
               ingest_report(actor, group.id, agent_id, available_result(ip),
                 execution_id: execution_id
               )

      assert {stats.devices_created, stats.hosts_available} == {0, 1}
      assert devices_at(actor, ip) == []
      assert [%{ip: ^ip, device_id: nil}] = host_result_snapshots(actor, execution_id)
    end

    test "an unknown reporter's answering host outside static targets leaves no forensic seed", %{
      actor: actor
    } do
      unique_id = Ash.UUID.generate()
      claimed_agent = "unknown-scope-#{unique_id}"
      register_reporter!(actor, claimed_agent)
      ip = doc_ip("unknown-scope-#{unique_id}", "203.0.113")

      group =
        reporter_group!(actor, unique_id, "unknown-scope", [claimed_agent], %{
          target_query: "in:devices tags.discovery_scope:#{unique_id}"
        })

      # No authenticated reporter: the batch is quarantined, which still records
      # availability anchors for the addresses it names.
      assert {:error, :conflicting_execution_reporter} =
               SweepResultsIngestor.ingest_results(
                 [available_result(ip)],
                 Ash.UUID.generate(),
                 actor: actor,
                 sweep_group_id: group.id,
                 agent_id: claimed_agent,
                 config_version: "unknown-scope-#{unique_id}"
               )

      assert devices_at(actor, ip) == []
    end

    test "groups discover by default, and existing rows take the column default", %{
      actor: actor
    } do
      unique_id = Ash.UUID.generate()
      group = reporter_group!(actor, unique_id, "default-discovery", [])
      assert group.discover_new_devices

      # ADD COLUMN ... NOT NULL DEFAULT true gives every pre-existing row true without
      # rewriting it, so groups that discovered before keep discovering.
      %{rows: [[default, nullable]]} =
        Repo.query!("""
        SELECT column_default, is_nullable
        FROM information_schema.columns
        WHERE table_schema = 'platform' AND table_name = 'sweep_groups'
          AND column_name = 'discover_new_devices'
        """)

      assert {default, nullable} == {"true", "NO"}
    end
  end
end
