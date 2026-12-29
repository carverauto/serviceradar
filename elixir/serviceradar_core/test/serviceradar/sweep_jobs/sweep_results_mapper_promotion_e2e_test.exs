defmodule ServiceRadar.SweepJobs.SweepResultsMapperPromotionE2ETest do
  use ServiceRadar.DataCase, async: false

  import ServiceRadar.TestSupport.SweepResultsFixtures

  alias ServiceRadar.Identity.DeviceLookup
  alias ServiceRadar.Identity.IdentityCache
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DevicePubSub
  alias ServiceRadar.NetworkDiscovery.MapperJob
  alias ServiceRadar.SweepJobs.MapperPromotion
  alias ServiceRadar.SweepJobs.SweepGroup
  alias ServiceRadar.SweepJobs.SweepResultsIngestor

  require Ash.Query

  @moduletag :integration

  setup_all :start_sweep_core
  setup :sweep_context

  test "ingest results promotes available unknown hosts into mapper discovery", %{
    actor: actor,
    agent_id: agent_id
  } do
    unique_id = Ash.UUID.generate()
    new_ip = unique_ip("promote-#{unique_id}")
    mapper_job_name = "mapper-promote-#{unique_id}"
    partition = "default"

    {:ok, _agent} =
      Agent
      |> Ash.Changeset.for_create(:register, %{uid: agent_id}, actor: actor)
      |> Ash.create(actor: actor)

    {:ok, group} =
      SweepGroup
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Sweep Promote #{unique_id}",
          partition: partition,
          agent_id: agent_id,
          static_targets: [new_ip]
        },
        actor: actor,
        actor: actor
      )
      |> Ash.create()

    {:ok, mapper_job} =
      MapperJob
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: mapper_job_name,
          partition: partition,
          discovery_mode: :snmp,
          discovery_type: :full
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    dispatcher = fn job, opts ->
      send(
        self(),
        {:mapper_dispatch, job.id, job.name, Keyword.get(opts, :seeds),
         Keyword.get(opts, :trigger_source)}
      )

      {:ok, "cmd-#{unique_id}"}
    end

    results = [
      %{
        "host_ip" => new_ip,
        "hostname" => "mikrotik-promote-#{unique_id}",
        "available" => true,
        "icmp_response_time_ns" => 2_000_000
      }
    ]

    execution_id = Ash.UUID.generate()

    assert {:ok, stats} =
             SweepResultsIngestor.ingest_results(results, execution_id,
               actor: actor,
               sweep_group_id: group.id,
               agent_id: agent_id,
               authenticated_agent_id: agent_id,
               config_version: "hash-promote-#{unique_id}",
               mapper_promotion_opts: [dispatcher: dispatcher, cooldown_seconds: 900]
             )

    assert stats.mapper_dispatched == 1
    assert stats.mapper_suppressed == 0
    assert stats.mapper_skipped == 0
    assert stats.mapper_failed == 0

    mapper_job_id = mapper_job.id
    assert_receive {:mapper_dispatch, ^mapper_job_id, ^mapper_job_name, [^new_ip], "sweep"}

    assert {:ok, device_page} =
             Device
             |> Ash.Query.filter(ip == ^new_ip)
             |> Ash.read(actor: actor)

    [device] = device_page.results

    assert device.metadata["sweep_mapper_promotion"]["last_status"] == "dispatched"
    assert device.metadata["sweep_mapper_promotion"]["last_reason"] == "mapper_dispatched"
    assert device.metadata["sweep_mapper_promotion"]["mapper_job_id"] == mapper_job.id
    assert device.metadata["sweep_mapper_promotion"]["command_id"] == "cmd-#{unique_id}"
  end

  # A chunk's promotion state is written in one statement. It must still merge into
  # each live candidate's metadata rather than replace it, leave a tombstoned
  # candidate untouched, and announce each changed device the way the Device
  # update action's notifier does.
  test "mapper promotion merges each live candidate's state and announces it", %{
    actor: actor,
    agent_id: agent_id
  } do
    unique_id = Ash.UUID.generate()
    n = System.unique_integer([:positive, :monotonic])
    [live_ip, other_ip, deleted_ip] = for k <- 0..2, do: "203.0.113.#{rem(n * 3 + k, 254) + 1}"

    {:ok, _agent} =
      Agent
      |> Ash.Changeset.for_create(:register, %{uid: agent_id}, actor: actor)
      |> Ash.create(actor: actor)

    {:ok, group} =
      SweepGroup
      |> Ash.Changeset.for_create(
        :create,
        %{name: "Sweep Promote Batch #{unique_id}", partition: "default", agent_id: agent_id},
        actor: actor
      )
      |> Ash.create()

    {:ok, _mapper_job} =
      MapperJob
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "mapper-promote-batch-#{unique_id}",
          partition: "default",
          discovery_mode: :snmp,
          discovery_type: :full
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    create = fn ip, metadata ->
      {:ok, device} =
        Device
        |> Ash.Changeset.for_create(
          :create,
          %{
            uid: "device-promote-batch-#{Ash.UUID.generate()}",
            ip: ip,
            hostname: "promote-batch-#{ip}",
            metadata: metadata
          },
          actor: actor
        )
        |> Ash.create()

      device
    end

    live = create.(live_ip, %{"rdns_hostname" => "keep-me"})
    other = create.(other_ip, %{})
    deleted = create.(deleted_ip, %{})

    {:ok, _} =
      deleted
      |> Ash.Changeset.for_update(
        :soft_delete,
        %{deleted_reason: "test", deleted_by: "sweep_results_flow_e2e"},
        actor: actor
      )
      |> Ash.update()

    IdentityCache.put(live_ip, %{
      canonical_device_id: live.uid,
      partition: "default",
      metadata_hash: nil,
      attributes: %{"ip" => live_ip, "partition" => "default"},
      updated_at: DateTime.utc_now()
    })

    on_exit(fn -> IdentityCache.delete(live_ip) end)
    DevicePubSub.subscribe()

    results =
      for ip <- [live_ip, other_ip, deleted_ip],
          do: %{"host_ip" => ip, "available" => true, "icmp_response_time_ns" => 1_000_000}

    device_map =
      DeviceLookup.batch_lookup_by_ip([live_ip, other_ip, deleted_ip],
        actor: actor,
        include_deleted: true,
        use_cache: false,
        partition: "default"
      )

    MapperPromotion.promote(results, device_map, group.id, agent_id,
      actor: actor,
      dispatcher: fn _job, _opts -> {:ok, "cmd-#{unique_id}"} end,
      cooldown_seconds: 900
    )

    {:ok, live_after} = Device.get_by_uid(live.uid, false, actor: actor)
    assert live_after.metadata["rdns_hostname"] == "keep-me"
    assert live_after.metadata["sweep_mapper_promotion"]["last_status"] == "dispatched"
    assert live_after.metadata["sweep_mapper_promotion"]["last_ip"] == live_ip
    assert live_after.metadata["sweep_mapper_promotion"]["command_id"] == "cmd-#{unique_id}"

    {:ok, other_after} = Device.get_by_uid(other.uid, false, actor: actor)
    assert other_after.metadata["sweep_mapper_promotion"]["last_ip"] == other_ip

    {:ok, deleted_after} = Device.get_by_uid(deleted.uid, true, actor: actor)
    assert deleted_after.deleted_at
    refute Map.has_key?(deleted_after.metadata || %{}, "sweep_mapper_promotion")

    live_uid = live.uid
    other_uid = other.uid
    deleted_uid = deleted.uid

    assert_receive {:device_updated, ^live_uid,
                    %{metadata: %{"rdns_hostname" => "keep-me", "sweep_mapper_promotion" => _}}}

    assert_receive {:device_updated, ^other_uid, %{metadata: %{"sweep_mapper_promotion" => _}}}
    refute_receive {:device_updated, ^deleted_uid, _device}, 100
    assert is_nil(IdentityCache.get(live_ip))
  end

  test "ingest results ignores stale identity cache during mapper promotion", %{
    actor: actor,
    agent_id: agent_id
  } do
    unique_id = Ash.UUID.generate()
    new_ip = unique_ip("stale-cache-#{unique_id}")
    mapper_job_name = "mapper-stale-cache-#{unique_id}"
    partition = "default"

    IdentityCache.put(new_ip, %{
      canonical_device_id: "sr:stale-cache-#{unique_id}",
      partition: partition,
      metadata_hash: nil,
      attributes: %{"ip" => new_ip, "partition" => partition},
      updated_at: DateTime.utc_now()
    })

    on_exit(fn -> IdentityCache.delete(new_ip) end)

    {:ok, _agent} =
      Agent
      |> Ash.Changeset.for_create(:register, %{uid: agent_id}, actor: actor)
      |> Ash.create(actor: actor)

    {:ok, group} =
      SweepGroup
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Sweep Stale Cache #{unique_id}",
          partition: partition,
          agent_id: agent_id,
          static_targets: [new_ip]
        },
        actor: actor,
        actor: actor
      )
      |> Ash.create()

    {:ok, mapper_job} =
      MapperJob
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: mapper_job_name,
          partition: partition,
          discovery_mode: :snmp,
          discovery_type: :full
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    dispatcher = fn job, opts ->
      send(
        self(),
        {:stale_cache_dispatch, job.id, job.name, Keyword.get(opts, :seeds)}
      )

      {:ok, "cmd-stale-cache-#{unique_id}"}
    end

    assert {:ok, stats} =
             SweepResultsIngestor.ingest_results(
               [
                 %{
                   "host_ip" => new_ip,
                   "hostname" => "stale-cache-#{unique_id}",
                   "available" => true
                 }
               ],
               Ash.UUID.generate(),
               actor: actor,
               sweep_group_id: group.id,
               agent_id: agent_id,
               authenticated_agent_id: agent_id,
               config_version: "hash-stale-cache-#{unique_id}",
               mapper_promotion_opts: [dispatcher: dispatcher, cooldown_seconds: 900]
             )

    assert stats.devices_created == 1
    assert stats.mapper_dispatched == 1

    mapper_job_id = mapper_job.id
    assert_receive {:stale_cache_dispatch, ^mapper_job_id, ^mapper_job_name, [^new_ip]}

    assert {:ok, device_page} =
             Device
             |> Ash.Query.filter(ip == ^new_ip)
             |> Ash.read(actor: actor)

    [device] = device_page.results
    assert device.uid != "sr:stale-cache-#{unique_id}"
    assert device.metadata["sweep_mapper_promotion"]["last_status"] == "dispatched"

    assert device.metadata["sweep_mapper_promotion"]["command_id"] ==
             "cmd-stale-cache-#{unique_id}"
  end

  test "mapper promotion skips stale device map entries without metadata writes", %{
    actor: actor,
    agent_id: agent_id
  } do
    unique_id = Ash.UUID.generate()
    ip = unique_ip("stale-promotion-map-#{unique_id}")
    partition = "default"
    active_uid = "device-stale-promotion-active-#{unique_id}"
    stale_uid = "device-stale-promotion-stale-#{unique_id}"

    {:ok, device} =
      Device
      |> Ash.Changeset.for_create(
        :create,
        %{
          uid: active_uid,
          ip: ip,
          hostname: "active-owner-#{unique_id}",
          discovery_sources: ["armis"],
          metadata: %{},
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
          name: "Sweep Stale Promotion Map #{unique_id}",
          partition: partition,
          agent_ids: []
        },
        actor: actor
      )
      |> Ash.create()

    stats =
      MapperPromotion.promote(
        [%{"host_ip" => ip, "available" => true}],
        %{ip => %{canonical_device_id: stale_uid}},
        group.id,
        agent_id,
        actor: actor,
        dispatcher: fn _job, _opts ->
          send(self(), :unexpected_stale_promotion_dispatch)
          {:ok, "unexpected"}
        end
      )

    assert stats.dispatched == 0
    assert stats.skipped == 1
    refute_receive :unexpected_stale_promotion_dispatch

    assert {:ok, reloaded} = Ash.get(Device, device.uid, actor: actor)
    refute Map.has_key?(reloaded.metadata || %{}, "sweep_mapper_promotion")
  end
end
