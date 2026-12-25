defmodule ServiceRadar.NetworkDiscovery.MapperJobRunNowTest do
  use ServiceRadar.DataCase, async: false

  alias Ash.Error.Changes.InvalidChanges
  alias Ash.Error.Invalid
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Ingestion.StatusIngestor
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.NetworkDiscovery.MapperJob
  alias ServiceRadar.NetworkDiscovery.MapperResultsIngestor
  alias ServiceRadar.NetworkDiscovery.MapperScheduleWorker
  alias ServiceRadar.NetworkDiscovery.MapperSeed
  alias ServiceRadar.TestSupport

  @moduletag :integration

  @no_online_mapper_message "No online mapper-capable agent is available for this discovery job. Connect one in the selected partition or assign an online mapper agent, then try again."
  @assigned_mapper_offline_message "The assigned mapper agent is offline. Reconnect it or assign an online mapper agent, then try again."

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  test "run_now reports an actionable validation error when no mapper agent is online" do
    actor = SystemActor.system(:mapper_job_run_now_test)
    unique = System.unique_integer([:positive])

    assert {:ok, job} =
             MapperJob
             |> Ash.Changeset.for_create(
               :create,
               %{name: "Unassigned offline mapper #{unique}", enabled: false},
               actor: actor
             )
             |> Ash.create()

    assert_invalid_assignment(job, actor, @no_online_mapper_message)
  end

  test "run_now reports an actionable validation error when its assigned agent is offline" do
    actor = SystemActor.system(:mapper_job_run_now_test)
    unique = System.unique_integer([:positive])
    agent_id = "offline-mapper-agent-#{unique}"

    assert {:ok, _agent} =
             Agent
             |> Ash.Changeset.for_create(
               :register,
               %{uid: agent_id, metadata: %{"partition_id" => "default"}},
               actor: actor
             )
             |> Ash.create()

    assert {:ok, job} =
             MapperJob
             |> Ash.Changeset.for_create(
               :create,
               %{
                 name: "Assigned offline mapper #{unique}",
                 agent_id: agent_id,
                 enabled: false
               },
               actor: actor
             )
             |> Ash.create()

    assert_invalid_assignment(job, actor, @assigned_mapper_offline_message)
  end

  @tag :mapper_seeds
  test "reconciling on restart keeps one durable timer for the current interval" do
    actor = SystemActor.system(:test)
    suffix = Ash.UUID.generate()

    attrs = %{
      name: "Example schedule #{suffix}",
      interval: "15m",
      options: %{"seed_query" => ~s(in:agents host:"unused-#{suffix}.example.com")}
    }

    job = Ash.create!(MapperJob, attrs, action: :create, actor: actor)

    manual =
      Ash.create!(MapperJob, %{name: "Example manual #{suffix}"}, action: :create, actor: actor)

    disabled =
      Ash.create!(
        MapperJob,
        Map.merge(attrs, %{name: "Example disabled #{suffix}", enabled: false}),
        action: :create,
        actor: actor
      )

    tick = %Oban.Job{args: %{}}
    assert :ok = MapperScheduleWorker.perform(tick)
    assert :ok = MapperScheduleWorker.perform(tick)
    assert [first] = timers(job)
    assert first.args == %{"job_id" => job.id, "interval" => "15m"}
    assert timers(manual) == []
    assert timers(disabled) == []

    Ash.update!(job, %{interval: "45m"}, action: :update, actor: actor)
    assert :ok = MapperScheduleWorker.perform(tick)
    assert :ok = MapperScheduleWorker.perform(tick)
    assert Enum.sort(Enum.map(timers(job), & &1.args["interval"])) == ["15m", "45m"]
    assert :ok = MapperScheduleWorker.perform(first)
    assert is_nil(Ash.get!(MapperJob, job.id, actor: actor).last_run_at)
  end

  defp due_timer(job, age_seconds) do
    created = DateTime.shift(DateTime.utc_now(), second: -age_seconds)

    %Oban.Job{
      args: %{"job_id" => job.id, "interval" => job.interval},
      inserted_at: created,
      scheduled_at: created
    }
  end

  defp assert_next_run(timer, seconds) do
    assert {:snooze, delay} = MapperScheduleWorker.perform(timer)
    assert delay in (seconds - 15)..seconds
  end

  defp timers(job) do
    [repo: ServiceRadar.Repo, prefix: "platform", worker: MapperScheduleWorker]
    |> Oban.Testing.all_enqueued()
    |> Enum.filter(&(&1.args["job_id"] == job.id))
  end

  @tag :mapper_seeds
  test "an empty query never falls back to the stored job and stale timers retire on edit or disable" do
    actor = SystemActor.system(:test)
    suffix = Ash.UUID.generate()

    attrs = %{
      name: "Schedule #{suffix}",
      partition: "example-#{suffix}",
      interval: "1m30s",
      options: %{"seed_query" => ~s(in:devices hostname:"unused-#{suffix}.example.com")}
    }

    job = Ash.create!(MapperJob, attrs, action: :create, actor: actor)

    assert {:error, %Invalid{errors: errors}} =
             Ash.update(job, %{}, action: :run_now, actor: actor)

    assert Enum.any?(errors, fn
             %InvalidChanges{fields: [:options], message: message} ->
               message =~ "No eligible seed targets"

             _ ->
               false
           end)

    due = due_timer(job, 0)
    assert_next_run(due, 90)
    failed = Ash.get!(MapperJob, job.id, actor: actor)
    assert failed.last_run_status == :error
    assert failed.last_run_error =~ "No eligible seed targets"
    assert is_nil(failed.last_run_interface_count)
    assert is_nil(failed.last_run_at)
    assert_next_run(due, 90)
    assert_next_run(due_timer(job, 200), 70)

    changed = Ash.update!(job, %{interval: "30m"}, action: :update, actor: actor)
    assert :ok = MapperScheduleWorker.perform(due)
    disabled = Ash.update!(changed, %{enabled: false}, action: :update, actor: actor)
    new_due = due_timer(changed, 0)
    assert :ok = MapperScheduleWorker.perform(new_due)

    Ash.create!(MapperSeed, %{mapper_job_id: job.id, seed: "192.0.2.19"},
      action: :create,
      actor: actor
    )

    restored =
      Ash.update!(disabled, %{enabled: true, options: %{}}, action: :update, actor: actor)

    assert :ok = MapperScheduleWorker.perform(new_due)
    assert :ok = Ash.destroy(restored, actor: actor)
    assert :ok = MapperScheduleWorker.perform(new_due)
  end

  @tag :mapper_seeds
  test "Run now and the timer refuse a list the collector cannot report back" do
    actor = SystemActor.system(:test)
    suffix = Ash.UUID.generate()

    job =
      Ash.create!(
        MapperJob,
        %{
          name: "Oversized #{suffix}",
          partition: "example-#{suffix}",
          interval: "15m",
          options: %{"seed_query" => ~s(in:devices hostname:"unused-#{suffix}.example.com")}
        },
        action: :create,
        actor: actor
      )

    for n <- 1..40 do
      seed = "host#{n}." <> String.duplicate("a", 1_700)
      Ash.create!(MapperSeed, %{mapper_job_id: job.id, seed: seed}, action: :create, actor: actor)
    end

    assert {:error, %Invalid{errors: errors}} =
             Ash.update(job, %{}, action: :run_now, actor: actor)

    assert Enum.any?(errors, &(&1.message =~ "size limit"))
    assert_next_run(due_timer(job, 0), 900)
    assert Ash.get!(MapperJob, job.id, actor: actor).last_run_error =~ "size limit"
  end

  describe "mapper run diagnostics ingestion" do
    test "StatusIngestor records total failure run status with 0 interfaces and enforces ownership" do
      actor = SystemActor.system(:mapper_job_run_now_test)
      unique = System.unique_integer([:positive])
      t1 = DateTime.truncate(DateTime.utc_now(), :second)
      t2 = DateTime.shift(t1, second: 10)
      t0 = DateTime.shift(t1, second: -10)
      t3 = DateTime.shift(t2, second: 10)

      Agent
      |> Ash.Changeset.for_create(
        :register,
        %{uid: "agent-a-#{unique}", metadata: %{"partition_id" => "site-a-#{unique}"}},
        actor: actor
      )
      |> Ash.create!()

      job =
        MapperJob
        |> Ash.create!(
          %{
            name: "Run status job #{unique}",
            partition: "site-a-#{unique}",
            agent_id: "agent-a-#{unique}",
            discovery_mode: :snmp,
            discovery_type: :full
          },
          action: :create,
          actor: actor
        )
        |> Ash.update!(
          %{
            last_run_at: t1,
            last_run_status: :success,
            last_run_interface_count: 307,
            last_run_error: nil
          },
          action: :record_run,
          actor: actor
        )

      # Cross-agent, cross-partition, and stale reports must be ignored.
      for {agent_id, partition, ts, err} <- [
            {"agent-b-#{unique}", "site-a-#{unique}", t2, "spoofed"},
            {"agent-a-#{unique}", "site-b-#{unique}", t2, "wrong partition"},
            {"agent-a-#{unique}", "site-a-#{unique}", t0, "stale error"}
          ] do
        :ok =
          StatusIngestor.ingest(%{
            service_type: "mapper_run_status",
            agent_id: agent_id,
            partition: partition,
            message:
              Jason.encode!(%{
                "mapper_job_id" => job.id,
                "status" => "error",
                "error" => err,
                "interface_count" => 0,
                "completed_at" => DateTime.to_iso8601(ts)
              })
          })
      end

      assert Ash.get!(MapperJob, job.id, actor: actor).last_run_status == :success

      # Valid total failure updates status to :error, clears stale count to 0, records error.
      :ok =
        StatusIngestor.ingest(%{
          service_type: "mapper_run_status",
          agent_id: "agent-a-#{unique}",
          partition: "site-a-#{unique}",
          message:
            Jason.encode!(%{
              "mapper_job_id" => job.id,
              "discovery_id" => "disc-#{unique}",
              "status" => "error",
              "error" => "2/2 seeds failed (192.0.2.10: timeout)",
              "interface_count" => 0,
              "completed_at" => DateTime.to_iso8601(t2)
            })
        })

      assert %{
               last_run_status: :error,
               last_run_interface_count: 0,
               last_run_error: "2/2 seeds failed (192.0.2.10: timeout)",
               last_run_at: ^t2
             } = Ash.get!(MapperJob, job.id, actor: actor)

      # Sweep-triggered run status advances last_run_at only without clearing :error or count.
      :ok =
        StatusIngestor.ingest(%{
          service_type: "mapper_run_status",
          agent_id: "agent-a-#{unique}",
          partition: "site-a-#{unique}",
          message:
            Jason.encode!(%{
              "mapper_job_id" => job.id,
              "trigger_source" => "sweep",
              "status" => "success",
              "interface_count" => 12,
              "completed_at" => DateTime.to_iso8601(t3)
            })
        })

      assert %{
               last_run_at: ^t3,
               last_run_status: :error,
               last_run_interface_count: 0,
               last_run_error: "2/2 seeds failed (192.0.2.10: timeout)"
             } = Ash.get!(MapperJob, job.id, actor: actor)
    end

    test "StatusIngestor records run status for a partition-wide job without an agent_id" do
      actor = SystemActor.system(:mapper_job_run_now_test)
      unique = System.unique_integer([:positive])
      completed_at = DateTime.truncate(DateTime.utc_now(), :second)

      job =
        Ash.create!(
          MapperJob,
          %{
            name: "Partition-wide run status job #{unique}",
            partition: "site-c-#{unique}",
            discovery_mode: :snmp,
            discovery_type: :full
          },
          action: :create,
          actor: actor
        )

      assert is_nil(job.agent_id)

      :ok =
        StatusIngestor.ingest(%{
          service_type: "mapper_run_status",
          agent_id: "agent-c-#{unique}",
          partition: "site-c-#{unique}",
          message:
            Jason.encode!(%{
              "mapper_job_id" => job.id,
              "status" => "error",
              "error" => "1/1 seeds failed (192.0.2.20: timeout)",
              "interface_count" => 0,
              "completed_at" => DateTime.to_iso8601(completed_at)
            })
        })

      assert %{
               last_run_status: :error,
               last_run_interface_count: 0,
               last_run_error: "1/1 seeds failed (192.0.2.20: timeout)",
               last_run_at: ^completed_at
             } = Ash.get!(MapperJob, job.id, actor: actor)
    end

    test "ingest_interfaces honors sweep trigger, partial errors, empty resolved records, and stale timestamps" do
      actor = SystemActor.system(:mapper_job_run_now_test)
      unique = System.unique_integer([:positive])
      partition = "diag-#{unique}"
      t1 = DateTime.truncate(DateTime.utc_now(), :second)
      t2 = DateTime.shift(t1, second: 10)
      t3 = DateTime.shift(t2, second: 10)
      t4 = DateTime.shift(t3, second: 10)

      device =
        Ash.create!(
          Device,
          %{
            uid: "sr:diag-#{unique}",
            partition: partition,
            ip: "192.0.2.77",
            hostname: "diag-#{unique}.example.com",
            created_time: t1,
            modified_time: t1
          },
          action: :create,
          actor: actor
        )

      job =
        MapperJob
        |> Ash.create!(
          %{
            name: "Interface diag #{unique}",
            partition: partition,
            discovery_mode: :snmp,
            discovery_type: :full
          },
          action: :create,
          actor: actor
        )
        |> Ash.update!(
          %{
            last_run_at: t1,
            last_run_status: :error,
            last_run_interface_count: 3,
            last_run_error: "prior seed failure"
          },
          action: :record_run,
          actor: actor
        )

      # Sweep-triggered interfaces advance last_run_at without clearing prior :error.
      :ok =
        MapperResultsIngestor.ingest_interfaces(
          Jason.encode!([
            %{
              "device_id" => device.uid,
              "device_ip" => device.ip,
              "partition" => partition,
              "if_index" => 1,
              "if_name" => "eth0",
              "timestamp" => DateTime.to_iso8601(t2),
              "metadata" => %{"mapper_job_id" => job.id, "trigger_source" => "sweep"}
            }
          ]),
          %{}
        )

      assert %{
               last_run_at: ^t2,
               last_run_status: :error,
               last_run_interface_count: 3,
               last_run_error: "prior seed failure"
             } = Ash.get!(MapperJob, job.id, actor: actor)

      # Partial failure records :error and full multi-batch interface count.
      :ok =
        MapperResultsIngestor.ingest_interfaces(
          Jason.encode!([
            %{
              "device_id" => device.uid,
              "device_ip" => device.ip,
              "partition" => partition,
              "if_index" => 2,
              "if_name" => "eth1",
              "timestamp" => DateTime.to_iso8601(t3),
              "metadata" => %{
                "mapper_job_id" => job.id,
                "mapper_run_error" => "1/2 seeds failed (192.0.2.78: timeout)",
                "mapper_run_interface_count" => "5"
              }
            }
          ]),
          %{}
        )

      assert %{
               last_run_at: ^t3,
               last_run_status: :error,
               last_run_interface_count: 5,
               last_run_error: "1/2 seeds failed (192.0.2.78: timeout)"
             } = Ash.get!(MapperJob, job.id, actor: actor)

      # Stale out-of-order success batch (t2 < t3) must not overwrite :error.
      :ok =
        MapperResultsIngestor.ingest_interfaces(
          Jason.encode!([
            %{
              "device_id" => device.uid,
              "device_ip" => device.ip,
              "partition" => partition,
              "if_index" => 3,
              "if_name" => "eth2",
              "timestamp" => DateTime.to_iso8601(t2),
              "metadata" => %{"mapper_job_id" => job.id}
            }
          ]),
          %{}
        )

      assert %{
               last_run_status: :error,
               last_run_error: "1/2 seeds failed (192.0.2.78: timeout)",
               last_run_at: ^t3
             } = Ash.get!(MapperJob, job.id, actor: actor)

      # Empty classified_records sets count 0 and :error.
      :ok =
        MapperResultsIngestor.ingest_interfaces(
          Jason.encode!([
            %{
              "device_id" => nil,
              "device_ip" => nil,
              "partition" => partition,
              "if_index" => nil,
              "if_name" => nil,
              "timestamp" => DateTime.to_iso8601(t4),
              "metadata" => %{"mapper_job_id" => job.id}
            }
          ]),
          %{}
        )

      assert %{
               last_run_at: ^t4,
               last_run_status: :error,
               last_run_interface_count: 0,
               last_run_error: "no interfaces discovered"
             } = Ash.get!(MapperJob, job.id, actor: actor)
    end

    test "record_runs_from_payload and ingest_topology never clear :error or overwrite interface counts" do
      actor = SystemActor.system(:mapper_job_run_now_test)
      unique = System.unique_integer([:positive])
      partition = "topo-diag-#{unique}"
      t1 = DateTime.truncate(DateTime.utc_now(), :second)
      t2 = DateTime.shift(t1, second: 10)
      t3 = DateTime.shift(t2, second: 10)

      full_job =
        MapperJob
        |> Ash.create!(
          %{
            name: "Full job #{unique}",
            partition: partition,
            discovery_mode: :snmp,
            discovery_type: :full
          },
          action: :create,
          actor: actor
        )
        |> Ash.update!(
          %{
            last_run_at: t1,
            last_run_status: :error,
            last_run_interface_count: 14,
            last_run_error: "snmp auth failed"
          },
          action: :record_run,
          actor: actor
        )

      basic_job =
        Ash.create!(
          MapperJob,
          %{
            name: "Basic job #{unique}",
            partition: partition,
            discovery_mode: :snmp,
            discovery_type: :basic
          },
          action: :create,
          actor: actor
        )

      :ok =
        MapperResultsIngestor.record_runs_from_payload(
          Jason.encode!([
            %{
              "device_id" => "sr:dev-1-#{unique}",
              "ip" => "192.0.2.90",
              "partition" => partition,
              "timestamp" => DateTime.to_iso8601(t2),
              "metadata" => %{"mapper_job_id" => full_job.id}
            },
            %{
              "device_id" => "sr:dev-2-#{unique}",
              "ip" => "192.0.2.91",
              "partition" => partition,
              "timestamp" => DateTime.to_iso8601(t2),
              "metadata" => %{"mapper_job_id" => basic_job.id}
            }
          ])
        )

      assert %{
               last_run_at: ^t2,
               last_run_status: :error,
               last_run_error: "snmp auth failed",
               last_run_interface_count: 14
             } = Ash.get!(MapperJob, full_job.id, actor: actor)

      assert %{
               last_run_at: ^t2,
               last_run_status: :success,
               last_run_interface_count: nil
             } = Ash.get!(MapperJob, basic_job.id, actor: actor)

      :ok =
        MapperResultsIngestor.ingest_topology(
          Jason.encode!([
            %{
              "protocol" => "LLDP",
              "local_device_ip" => "192.0.2.90",
              "local_device_id" => "sr:dev-1-#{unique}",
              "neighbor_mgmt_addr" => "192.0.2.91",
              "timestamp" => DateTime.to_iso8601(t3),
              "metadata" => %{"mapper_job_id" => full_job.id}
            }
          ]),
          %{}
        )

      assert %{
               last_run_at: ^t3,
               last_run_status: :error,
               last_run_error: "snmp auth failed",
               last_run_interface_count: 14
             } = Ash.get!(MapperJob, full_job.id, actor: actor)
    end
  end

  defp assert_invalid_assignment(job, actor, expected_message) do
    assert {:error, %Invalid{errors: errors}} =
             job
             |> Ash.Changeset.for_update(:run_now, %{}, actor: actor)
             |> Ash.update()

    assert Enum.any?(errors, fn
             %InvalidChanges{fields: [:agent_id], message: ^expected_message} -> true
             _other -> false
           end)
  end
end
