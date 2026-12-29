defmodule ServiceRadar.SweepJobs.SweepResultsMapperSelectionE2ETest do
  use ServiceRadar.DataCase, async: false

  import ServiceRadar.TestSupport.SweepResultsFixtures

  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.NetworkDiscovery.MapperJob
  alias ServiceRadar.SweepJobs.MapperPromotion
  alias ServiceRadar.SweepJobs.SweepGroup
  alias ServiceRadar.SweepJobs.SweepResultsIngestor

  require Ash.Query

  @moduletag :integration

  setup_all :start_sweep_core
  setup :sweep_context

  test "ingest results skips mapper promotion for the sweep agent's own managed device", %{
    actor: actor,
    agent_id: agent_id
  } do
    unique_id = Ash.UUID.generate()
    ip = unique_ip("self-#{unique_id}")
    partition = "default"
    device_uid = "device-self-#{unique_id}"

    {:ok, _agent} =
      Agent
      |> Ash.Changeset.for_create(:register, %{uid: agent_id}, actor: actor)
      |> Ash.create(actor: actor)

    {:ok, _device} =
      Device
      |> Ash.Changeset.for_create(
        :create,
        %{
          uid: device_uid,
          ip: ip,
          hostname: "self-device-#{unique_id}",
          agent_id: agent_id,
          is_available: true,
          is_managed: true,
          is_trusted: true,
          discovery_sources: ["agent"]
        },
        actor: actor
      )
      |> Ash.create()

    {:ok, group} =
      SweepGroup
      |> Ash.Changeset.for_create(
        :create,
        %{name: "Sweep Self #{unique_id}", partition: partition, agent_id: agent_id},
        actor: actor,
        actor: actor
      )
      |> Ash.create()

    {:ok, _mapper_job} =
      MapperJob
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "mapper-self-#{unique_id}",
          partition: partition,
          discovery_mode: :snmp,
          discovery_type: :full
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    assert {:ok, stats} =
             SweepResultsIngestor.ingest_results(
               [%{"host_ip" => ip, "available" => true}],
               Ash.UUID.generate(),
               actor: actor,
               sweep_group_id: group.id,
               agent_id: agent_id,
               authenticated_agent_id: agent_id,
               config_version: "hash-self-#{unique_id}",
               mapper_promotion_opts: [
                 dispatcher: fn _job, _opts ->
                   send(self(), :unexpected_self_dispatch)
                   {:ok, "unexpected"}
                 end,
                 cooldown_seconds: 900
               ]
             )

    assert stats.mapper_dispatched == 0
    assert stats.mapper_skipped == 1
    refute_receive :unexpected_self_dispatch

    assert {:ok, device_page} =
             Device
             |> Ash.Query.filter(ip == ^ip)
             |> Ash.read(actor: actor)

    [device] = device_page.results

    assert device.metadata["sweep_mapper_promotion"]["last_status"] == "skipped"
    assert device.metadata["sweep_mapper_promotion"]["last_reason"] == "sweep_agent_device"
  end

  test "ingest results records skipped promotion when no eligible mapper job exists", %{
    actor: actor,
    agent_id: agent_id
  } do
    unique_id = Ash.UUID.generate()
    ip = unique_ip("skip-#{unique_id}")
    partition = "default"

    {:ok, group} =
      SweepGroup
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Sweep Skip #{unique_id}",
          partition: partition,
          agent_ids: [],
          static_targets: [ip]
        },
        actor: actor,
        actor: actor
      )
      |> Ash.create()

    assert {:ok, stats} =
             SweepResultsIngestor.ingest_results(
               [%{"host_ip" => ip, "available" => true}],
               Ash.UUID.generate(),
               actor: actor,
               sweep_group_id: group.id,
               agent_id: agent_id,
               authenticated_agent_id: agent_id,
               authenticated_partition_id: partition,
               config_version: "hash-skip-#{unique_id}",
               mapper_promotion_opts: [
                 dispatcher: fn _job, _opts ->
                   send(self(), :unexpected_dispatch)
                   {:ok, "unexpected"}
                 end
               ]
             )

    assert stats.mapper_dispatched == 0
    assert stats.mapper_skipped == 1
    refute_receive :unexpected_dispatch

    assert {:ok, device_page} =
             Device
             |> Ash.Query.filter(ip == ^ip)
             |> Ash.read(actor: actor)

    [device] = device_page.results
    assert device.metadata["sweep_mapper_promotion"]["last_status"] == "skipped"
    assert device.metadata["sweep_mapper_promotion"]["last_reason"] == "no_eligible_mapper_job"
  end

  test "mapper promotion pins partition-wide and dynamic jobs to sweep_agent_id and ignores remote-site jobs",
       %{actor: actor} do
    unique_id = Ash.UUID.generate()
    partition = "site-isolation-#{unique_id}"
    sweep_agent = "agent-site-a-#{unique_id}"
    remote_agent = "agent-site-b-#{unique_id}"
    ip_one = unique_ip("pin-partition-#{unique_id}")
    ip_two = unique_ip("pin-dynamic-#{unique_id}")

    {:ok, group} =
      SweepGroup
      |> Ash.Changeset.for_create(
        :create,
        %{name: "Sweep Site Isolation #{unique_id}", partition: partition, agent_ids: []},
        actor: actor
      )
      |> Ash.create()

    create_device = fn ip, suffix ->
      {:ok, device} =
        Device
        |> Ash.Changeset.for_create(
          :create,
          %{
            uid: "device-#{suffix}-#{unique_id}",
            ip: ip,
            partition: partition,
            hostname: "host-#{suffix}.example.com",
            discovery_sources: ["sweep"]
          },
          actor: actor
        )
        |> Ash.create()

      device
    end

    device_one = create_device.(ip_one, "one")
    device_two = create_device.(ip_two, "two")

    # Register the remote site agent so MapperJob :create's agent assignment validation passes.
    Agent
    |> Ash.Changeset.for_create(
      :register,
      %{uid: remote_agent, metadata: %{"partition_id" => partition}},
      actor: actor
    )
    |> Ash.create!()

    # A job pinned to a remote site agent must never be selected for sweep_agent.
    {:ok, _remote_job} =
      MapperJob
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "remote-pinned-#{unique_id}",
          partition: partition,
          agent_id: remote_agent,
          discovery_mode: :snmp,
          discovery_type: :full
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    {:ok, partition_job} =
      MapperJob
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "partition-wide-#{unique_id}",
          partition: partition,
          agent_id: nil,
          discovery_mode: :snmp,
          discovery_type: :full
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    dispatcher = fn job, opts ->
      send(
        self(),
        {:pinned_dispatch, job.id, job.agent_id, Keyword.get(opts, :agent_id),
         Keyword.get(opts, :seeds), Keyword.get(opts, :trigger_source)}
      )

      {:ok, "cmd-pinned-#{unique_id}"}
    end

    stats =
      MapperPromotion.promote(
        [%{"host_ip" => ip_one, "available" => true}],
        %{ip_one => %{canonical_device_id: device_one.uid}},
        group.id,
        sweep_agent,
        actor: actor,
        dispatcher: dispatcher,
        cooldown_seconds: 900
      )

    assert stats.dispatched == 1
    partition_job_id = partition_job.id

    assert_receive {:pinned_dispatch, ^partition_job_id, ^sweep_agent, ^sweep_agent, [^ip_one],
                    "sweep"}

    # With nil or blank sweep_agent_id, promotion refuses to dispatch to any job.
    nil_stats =
      MapperPromotion.promote(
        [%{"host_ip" => ip_two, "available" => true}],
        %{ip_two => %{canonical_device_id: device_two.uid}},
        group.id,
        nil,
        actor: actor,
        dispatcher: dispatcher,
        cooldown_seconds: 900
      )

    assert nil_stats == %{dispatched: 0, suppressed: 0, skipped: 1, failed: 0}
    refute_receive {:pinned_dispatch, _, _, _, _, _}

    {:ok, skipped_device} = Device.get_by_uid(device_two.uid, false, actor: actor)
    assert skipped_device.metadata["sweep_mapper_promotion"]["last_status"] == "skipped"

    assert skipped_device.metadata["sweep_mapper_promotion"]["last_reason"] ==
             "no_eligible_mapper_job"

    # A dynamic (seed_query) partition-wide job also pins to sweep_agent on dispatch.
    {:ok, _disabled_prev} =
      partition_job
      |> Ash.Changeset.for_update(:update, %{enabled: false}, actor: actor)
      |> Ash.update()

    {:ok, dynamic_job} =
      MapperJob
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "dynamic-partition-#{unique_id}",
          partition: partition,
          agent_id: nil,
          discovery_mode: :snmp,
          discovery_type: :full,
          options: %{"seed_query" => ~s(in:devices partition:"#{partition}")}
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    dynamic_stats =
      MapperPromotion.promote(
        [%{"host_ip" => ip_two, "available" => true}],
        %{ip_two => %{canonical_device_id: device_two.uid}},
        group.id,
        sweep_agent,
        actor: actor,
        dispatcher: dispatcher,
        cooldown_seconds: 900
      )

    assert dynamic_stats.dispatched == 1
    dynamic_job_id = dynamic_job.id

    assert_receive {:pinned_dispatch, ^dynamic_job_id, ^sweep_agent, ^sweep_agent, [^ip_two],
                    "sweep"}
  end
end
