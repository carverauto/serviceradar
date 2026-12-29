defmodule ServiceRadar.SweepJobs.SweepResultsMapperCooldownE2ETest do
  use ServiceRadar.DataCase, async: false

  import ServiceRadar.TestSupport.SweepResultsFixtures

  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.NetworkDiscovery.MapperJob
  alias ServiceRadar.SweepJobs.MapperPromotion
  alias ServiceRadar.SweepJobs.SweepGroup
  alias ServiceRadar.SweepJobs.SweepResultsIngestor

  @moduletag :integration

  setup_all :start_sweep_core
  setup :sweep_context

  @tag :mapper_seeds
  test "a query job's promotion cooldown follows its compound interval", %{
    actor: actor,
    agent_id: agent_id
  } do
    now = DateTime.truncate(DateTime.utc_now(), :second)

    for {source, elapsed, expected} <- [
          {:query, 91, :dispatched},
          {:query, 89, :suppressed},
          {:manual, 91, :suppressed}
        ] do
      suffix = Ash.UUID.generate()
      partition = "example-#{suffix}"

      options =
        if source == :query,
          do: %{"seed_query" => ~s(in:devices partition:"#{partition}")},
          else: %{}

      ip = unique_ip("cooldown-#{suffix}")

      device =
        Ash.create!(
          Device,
          %{
            uid: "device-#{suffix}",
            ip: ip,
            partition: partition,
            hostname: "#{suffix}.example.com"
          },
          action: :create,
          actor: actor
        )

      group =
        Ash.create!(
          SweepGroup,
          %{name: "Cooldown #{suffix}", partition: partition, agent_ids: []},
          action: :create,
          actor: actor
        )

      MapperJob
      |> Ash.create!(
        %{
          name: "Cooldown #{suffix}",
          partition: partition,
          discovery_mode: :snmp,
          interval: "1m30s",
          options: options
        },
        action: :create,
        actor: actor
      )
      |> Ash.update!(%{last_run_at: DateTime.shift(now, second: -elapsed)},
        action: :record_run,
        actor: actor
      )

      stats =
        MapperPromotion.promote(
          [%{"host_ip" => ip, "available" => true}],
          %{ip => %{canonical_device_id: device.uid}},
          group.id,
          agent_id,
          actor: actor,
          now: now,
          dispatcher: fn _job, _opts -> {:ok, "cmd-#{suffix}"} end
        )

      assert stats[expected] == 1
    end
  end

  test "ingest results dispatches mapper promotion once across multiple ingest batches", %{
    actor: actor,
    agent_id: agent_id
  } do
    unique_id = Ash.UUID.generate()
    ip_one = unique_ip("multibatch-one-#{unique_id}")
    ip_two = unique_ip("multibatch-two-#{unique_id}")
    mapper_job_name = "mapper-multibatch-#{unique_id}"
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
          name: "Sweep MultiBatch #{unique_id}",
          partition: partition,
          agent_id: agent_id,
          static_targets: [ip_one, ip_two]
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
        {:mapper_multibatch_dispatch, job.id, job.name, Enum.sort(Keyword.get(opts, :seeds, []))}
      )

      {:ok, "cmd-multibatch-#{unique_id}"}
    end

    filler_results =
      for idx <- 1..499 do
        %{
          "host_ip" => "10.3.200.#{idx}",
          "hostname" => "filler-#{unique_id}-#{idx}",
          "available" => false,
          "error" => "timeout"
        }
      end

    results =
      [
        %{
          "host_ip" => ip_one,
          "hostname" => "multibatch-one-#{unique_id}",
          "available" => true
        }
      ] ++
        filler_results ++
        [
          %{
            "host_ip" => ip_two,
            "hostname" => "multibatch-two-#{unique_id}",
            "available" => true
          }
        ]

    assert {:ok, stats} =
             SweepResultsIngestor.ingest_results(results, Ash.UUID.generate(),
               actor: actor,
               sweep_group_id: group.id,
               agent_id: agent_id,
               authenticated_agent_id: agent_id,
               config_version: "hash-multibatch-#{unique_id}",
               mapper_promotion_opts: [dispatcher: dispatcher, cooldown_seconds: 900]
             )

    assert stats.mapper_dispatched == 1

    mapper_job_id = mapper_job.id

    assert_receive {:mapper_multibatch_dispatch, ^mapper_job_id, ^mapper_job_name, seeds}
    assert seeds == Enum.sort([ip_one, ip_two])
    refute_receive {:mapper_multibatch_dispatch, _, _, _}
  end

  test "ingest results suppresses duplicate mapper promotion during cooldown", %{
    actor: actor,
    agent_id: agent_id
  } do
    unique_id = Ash.UUID.generate()
    ip = unique_ip("cooldown-#{unique_id}")
    mapper_job_name = "mapper-cooldown-#{unique_id}"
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
          name: "Sweep Cooldown #{unique_id}",
          partition: partition,
          agent_id: agent_id,
          static_targets: [ip]
        },
        actor: actor,
        actor: actor
      )
      |> Ash.create()

    {:ok, _mapper_job} =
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

    dispatcher = fn _job, opts ->
      send(self(), {:cooldown_dispatch, Keyword.get(opts, :seeds)})
      {:ok, "cmd-cooldown-#{unique_id}"}
    end

    results = [%{"host_ip" => ip, "available" => true}]

    assert {:ok, first_stats} =
             SweepResultsIngestor.ingest_results(results, Ash.UUID.generate(),
               actor: actor,
               sweep_group_id: group.id,
               agent_id: agent_id,
               authenticated_agent_id: agent_id,
               config_version: "hash-cooldown-first-#{unique_id}",
               mapper_promotion_opts: [dispatcher: dispatcher, cooldown_seconds: 900]
             )

    assert first_stats.mapper_dispatched == 1
    assert_receive {:cooldown_dispatch, [^ip]}

    assert {:ok, second_stats} =
             SweepResultsIngestor.ingest_results(results, Ash.UUID.generate(),
               actor: actor,
               sweep_group_id: group.id,
               agent_id: agent_id,
               authenticated_agent_id: agent_id,
               config_version: "hash-cooldown-second-#{unique_id}",
               mapper_promotion_opts: [dispatcher: dispatcher, cooldown_seconds: 900]
             )

    assert second_stats.mapper_dispatched == 0
    assert second_stats.mapper_suppressed == 1
    refute_receive {:cooldown_dispatch, _}
  end

  test "ingest results suppresses mapper promotion while mapper job interval is still active", %{
    actor: actor,
    agent_id: agent_id
  } do
    unique_id = Ash.UUID.generate()
    ip = unique_ip("interval-#{unique_id}")
    mapper_job_name = "mapper-interval-#{unique_id}"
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
          name: "Sweep Interval #{unique_id}",
          partition: partition,
          agent_id: agent_id,
          static_targets: [ip]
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
          interval: "5m",
          discovery_mode: :snmp,
          discovery_type: :full
        },
        actor: actor
      )
      |> Ash.create(actor: actor)

    {:ok, _updated_job} =
      mapper_job
      |> Ash.Changeset.for_update(
        :record_run,
        %{last_run_at: DateTime.truncate(DateTime.utc_now(), :second), last_run_status: :success}
      )
      |> Ash.update(actor: actor)

    assert {:ok, stats} =
             SweepResultsIngestor.ingest_results(
               [%{"host_ip" => ip, "available" => true}],
               Ash.UUID.generate(),
               actor: actor,
               sweep_group_id: group.id,
               agent_id: agent_id,
               authenticated_agent_id: agent_id,
               config_version: "hash-interval-#{unique_id}",
               mapper_promotion_opts: [
                 dispatcher: fn _job, _opts ->
                   send(self(), :unexpected_interval_dispatch)
                   {:ok, "unexpected"}
                 end
               ]
             )

    assert stats.mapper_dispatched == 0
    assert stats.mapper_suppressed == 1
    refute_receive :unexpected_interval_dispatch
  end
end
