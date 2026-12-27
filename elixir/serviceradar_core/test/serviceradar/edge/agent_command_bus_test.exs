defmodule ServiceRadar.Edge.AgentCommandBusTest do
  @moduledoc """
  Integration tests for command bus dispatch, status updates, and push-config delivery.
  """

  use ServiceRadar.DataCase, async: false

  alias Ash.Error.Invalid
  alias Netperf.V1.NetperfPermitV1
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.AgentCommands.PersistenceWorker
  alias ServiceRadar.AgentCommands.PubSub, as: AgentCommandPubSub
  alias ServiceRadar.AgentCommands.ResultCoordinationTaskSupervisor
  alias ServiceRadar.AgentCommands.StatusHandler
  alias ServiceRadar.AgentConfig.ConfigCache
  alias ServiceRadar.AgentConfig.ConfigInstance
  alias ServiceRadar.AgentConfig.ConfigServer
  alias ServiceRadar.Credentials.CredentialSecretResolutionAudit
  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.Edge.AgentCommand
  alias ServiceRadar.Edge.AgentCommandBus
  alias ServiceRadar.Edge.AgentGatewaySync
  alias ServiceRadar.Edge.IssuerKey
  alias ServiceRadar.Edge.NetperfPermitSigning
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceSNMPCredential
  alias ServiceRadar.NetworkDiscovery.MapperJob
  alias ServiceRadar.NetworkDiscovery.MapperMikrotikController
  alias ServiceRadar.NetworkDiscovery.MapperRun
  alias ServiceRadar.NetworkDiscovery.MapperScheduleWorker
  alias ServiceRadar.NetworkDiscovery.MapperSeed
  alias ServiceRadar.NetworkDiscovery.MapperUnifiController
  alias ServiceRadar.ProcessRegistry
  alias ServiceRadar.Repo
  alias ServiceRadar.Scans.ScanPolicySettings
  alias ServiceRadar.Security.RateLimiter
  alias ServiceRadar.TestSupport

  require Ash.Query

  @moduletag :integration

  # Invented camera inventory ids for the relay dispatch tests.
  @relay_source_id "0b8e7a5c-3d2f-4a61-8c9b-1e2f3a4b5c01"
  @relay_profile_id "0b8e7a5c-3d2f-4a61-8c9b-1e2f3a4b5c02"
  @relay_assignment_id "0b8e7a5c-3d2f-4a61-8c9b-1e2f3a4b5c03"

  defmodule TestControlSession do
    @moduledoc false
    use GenServer

    def start_link(opts) do
      GenServer.start_link(__MODULE__, opts, name: opts[:name])
    end

    @impl true
    def init(opts) do
      {:ok,
       %{
         test_pid: opts[:test_pid],
         agent_id: opts[:agent_id],
         partition_id: opts[:partition_id],
         ack_before_reply?: Keyword.get(opts, :ack_before_reply?, false),
         auto_result?: Keyword.get(opts, :auto_result?, false),
         reply_delay_ms: Keyword.get(opts, :reply_delay_ms, 0),
         delivery: Keyword.get(opts, :delivery),
         disconnect_after_push?: Keyword.get(opts, :disconnect_after_push?, false),
         marker: Keyword.get(opts, :marker)
       }}
    end

    @impl true
    def handle_call({:send_command, command, context}, _from, state) do
      if state.marker do
        send(state.test_pid, {:send_command, state.marker, command, context})
      else
        send(state.test_pid, {:send_command, command, context})
      end

      maybe_ack_before_reply(command, state)
      maybe_broadcast_result(command, context, state)
      if state.reply_delay_ms > 0, do: Process.sleep(state.reply_delay_ms)
      {:reply, {:ok, command.command_id}, state}
    end

    @impl true
    def handle_call({:push_config, response}, _from, state) do
      if state.marker do
        send(state.test_pid, {:push_config, state.marker, response})
      else
        send(state.test_pid, {:push_config, response})
      end

      {:reply, :ok, state}
    end

    @impl true
    def handle_call({:push_config, response, :report_delivery}, _from, state) do
      send(state.test_pid, {:push_config, response})

      if state.disconnect_after_push?,
        do: {:stop, :normal, {:ok, state.delivery}, state},
        else: {:reply, {:ok, state.delivery}, state}
    end

    @impl true
    def handle_call({:send_console_frame, frame}, _from, state) do
      send(state.test_pid, {:send_console_frame, state.marker, frame, nil})
      {:reply, :ok, state}
    end

    @impl true
    def handle_call({:send_console_frame, frame, evidence}, _from, state) do
      send(state.test_pid, {:send_console_frame, state.marker, frame, evidence})
      {:reply, :ok, state}
    end

    defp maybe_ack_before_reply(command, %{ack_before_reply?: true} = state) do
      send(
        StatusHandler,
        {:command_ack,
         %{
           command_id: command.command_id,
           command_type: command.command_type,
           agent_id: state.agent_id,
           partition_id: state.partition_id,
           message: "ack"
         }}
      )

      Process.sleep(25)
    end

    defp maybe_ack_before_reply(_command, _state), do: :ok

    defp maybe_broadcast_result(command, context, %{auto_result?: true} = state) do
      Task.start(fn ->
        Process.sleep(25)

        result = %{
          command_id: command.command_id,
          command_type: command.command_type,
          agent_id: state.agent_id,
          partition_id: state.partition_id,
          response_subject: Map.get(context, :response_subject),
          success: true,
          message: "done",
          payload: %{
            "agent_id" => state.agent_id,
            "matched" => true,
            "match_count" => 1,
            "freshness" => %{
              "verdict" => "fresh",
              "age_seconds" => 1,
              "stale_threshold_seconds" => 3600
            }
          }
        }

        # Ingress is what a real agent publishes. Command-scoped fan-out is what
        # collect_endpoint_inventory_cohort_results/2 actually waits on, and in
        # production that happens only after StatusHandler persists. The test
        # helper publishes both so aggregation does not stall behind a named
        # GenServer that integration shards share, or behind an ExUnit timeout
        # equal to the collect ceiling.
        AgentCommandPubSub.broadcast_result(result)
        AgentCommandPubSub.broadcast_persisted_result(result)
      end)
    end

    defp maybe_broadcast_result(_command, _context, _state), do: :ok
  end

  defmodule CrashingControlSession do
    @moduledoc false
    use GenServer

    def start(opts) do
      GenServer.start(__MODULE__, opts, name: opts[:name])
    end

    @impl true
    def init(_opts), do: {:ok, %{}}

    @impl true
    def handle_call({:push_config, _response}, _from, state) do
      {:stop, :shutdown, state}
    end
  end

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    if :ets.whereis(RateLimiter.__table__()) != :undefined do
      :ets.delete_all_objects(RateLimiter.__table__())
    end

    agent_id = "agent-#{System.unique_integer([:positive])}"
    actor = SystemActor.system(:agent_command_bus_test)
    {:ok, agent_id: agent_id, actor: actor}
  end

  describe "offline dispatch" do
    test "rejects hidden transmit payloads containing credential material", %{
      agent_id: agent_id,
      actor: actor
    } do
      command_type = "test.secret_transmit"

      assert {:error, :sensitive_transmit_payload_denied} =
               AgentCommandBus.dispatch(agent_id, command_type, %{"credential_ref" => "safe"},
                 transmit_payload: %{"api_token" => "PVEAPIToken=root@pam!sr=secret"}
               )

      commands =
        AgentCommand
        |> Ash.Query.filter(agent_id == ^agent_id and command_type == ^command_type)
        |> Ash.read!(actor: actor)

      assert commands == []
    end

    test "a northbound launch may carry its callback credentials and nothing else", %{
      agent_id: agent_id
    } do
      launch = fn input_values ->
        %{
          "schema" => "serviceradar.northbound_action_invocation.v1",
          "phase" => "launch",
          "targets" => [
            %{
              "northbound_job_id" => "job-1",
              "callback" => %{
                "path" => "/api/northbound/action-callbacks/job-1",
                "token" => "callback-token-sentinel",
                "signing_secret" => "callback-signing-sentinel"
              }
            }
          ],
          "input_values" => input_values
        }
      end

      assert {:error, {:agent_offline, ^agent_id}} =
               AgentCommandBus.dispatch(
                 agent_id,
                 "test.northbound_launch",
                 launch.(%{"limit" => 5})
               )

      assert {:error, :sensitive_transmit_payload_denied} =
               AgentCommandBus.dispatch(
                 agent_id,
                 "test.northbound_launch",
                 launch.(%{"token" => "input-token-sentinel"})
               )
    end

    test "fails fast and marks command offline", %{agent_id: agent_id, actor: actor} do
      command_type = "test.offline"

      assert {:error, {:agent_offline, ^agent_id}} =
               AgentCommandBus.dispatch(agent_id, command_type, %{reason: "offline"})

      command =
        AgentCommand
        |> Ash.Query.filter(agent_id == ^agent_id and command_type == ^command_type)
        |> Ash.read!(actor: actor)
        |> List.first()

      assert command
      assert command.status == :offline
      assert command.failure_reason == "agent_offline"
    end
  end

  @tag :mapper_seeds
  test "Run now and the scheduled worker refresh SRQL membership on one collector without leaking the selector",
       %{
         agent_id: collector,
         actor: actor
       } do
    suffix = Ash.UUID.generate()
    partition = "example-#{suffix}"
    hostname = "target-#{suffix}.example.com"

    Ash.create!(
      Agent,
      %{
        uid: collector,
        name: "Example collector",
        host: "192.0.2.200",
        port: 50_051,
        metadata: %{"partition_id" => partition}
      },
      action: :register_connected,
      actor: actor
    )

    query = ~s(in:devices hostname:"#{hostname}")

    job =
      Ash.create!(
        MapperJob,
        %{
          name: "Example discovery #{suffix}",
          interval: "7m",
          partition: partition,
          discovery_type: :interfaces,
          discovery_mode: :api,
          options: %{"seed_query" => query}
        },
        action: :create,
        actor: actor
      )

    manual = "192.0.2.84"
    Ash.create!(MapperSeed, %{mapper_job_id: job.id, seed: manual}, action: :create, actor: actor)
    now = DateTime.utc_now()

    device =
      Ash.create!(
        Device,
        %{
          uid: "sr:" <> Ash.UUID.generate(),
          partition: partition,
          ip: "192.0.2.45",
          hostname: hostname,
          type_id: 10,
          created_time: now,
          modified_time: now
        },
        action: :create,
        actor: actor
      )

    metadata = %{partition_id: partition, capabilities: ["mapper"]}
    start_control_session(collector, self(), metadata, marker: :first)
    start_control_session(collector <> "-other", self(), metadata, marker: :second)

    assert {:ok, _} = Ash.update(job, %{}, action: :run_now, actor: actor)
    assert_receive {:push_config, :first, response}, 2_000
    refute response.config_json =~ "seed_query"
    assert_receive {:send_command, :first, command, _}, 2_000
    assert command.command_type == "mapper.run_job"
    assert Jason.decode!(command.payload_json)["seeds"] == [manual, device.ip]
    refute command.payload_json =~ query
    refute command.payload_json =~ "credentials"
    config_hash = Jason.decode!(response.config_json)["mapper"]["config_hash"]
    assert is_binary(config_hash)
    assert Jason.decode!(command.payload_json)["config_hash"] == config_hash

    # The stored acknowledgement may be older than what the collector runs now.
    :ok =
      AgentGatewaySync.record_config_ack(collector, %{
        config_version: response.config_version,
        acked_at: DateTime.utc_now(),
        section_statuses: []
      })

    Ash.update!(device, %{hostname: "moved-#{suffix}.example.com"}, action: :update, actor: actor)
    assert {:snooze, delay} = MapperScheduleWorker.perform(mapper_timer(job, 0))
    assert delay in 360..420
    assert_receive {:push_config, :first, %{not_modified: false}}, 2_000
    assert_receive {:send_command, :first, scheduled, _}, 2_000
    assert Jason.decode!(scheduled.payload_json)["seeds"] == [manual]
    assert Jason.decode!(scheduled.payload_json)["trigger_source"] == "schedule"
    refute_received {:send_command, :second, _, _}
    refute_received {:send_command, :first, _, _}
    assert is_nil(Ash.get!(MapperJob, job.id, actor: actor).last_run_status)
  end

  @tag :mapper_seeds
  test "a scheduled run waits for the collector's current dispatch and skips the slot that passed",
       %{
         agent_id: collector,
         actor: actor
       } do
    partition = "example-#{Ash.UUID.generate()}"

    Ash.create!(
      Agent,
      %{
        uid: collector,
        name: "Example collector",
        host: "192.0.2.201",
        port: 50_051,
        metadata: %{"partition_id" => partition}
      },
      action: :register_connected,
      actor: actor
    )

    job =
      Ash.create!(
        MapperJob,
        %{
          name: "Example queue #{partition}",
          interval: "7m",
          partition: partition,
          discovery_mode: :api,
          options: %{"seed_query" => ~s(in:devices hostname:"unused-#{partition}.example.com")}
        },
        action: :create,
        actor: actor
      )

    Ash.create!(MapperSeed, %{mapper_job_id: job.id, seed: "192.0.2.86"},
      action: :create,
      actor: actor
    )

    metadata = %{partition_id: partition, capabilities: ["mapper"]}
    TestSupport.drain_dependency_dispatcher_tasks()
    start_control_session(collector, self(), metadata)
    test_pid = self()
    lock = {MapperRun, partition, collector}

    holder =
      spawn_link(fn ->
        :global.trans({lock, self()}, fn ->
          send(test_pid, :held)

          receive do
            :release -> send(test_pid, :released)
          end
        end)
      end)

    assert_receive :held, 2_000
    run = Task.async(fn -> MapperScheduleWorker.perform(mapper_timer(job, 419_900)) end)
    refute_receive {:push_config, _}, 300
    send(holder, :release)
    assert {:snooze, delay} = Task.await(run, 30_000)
    assert delay in 360..420

    {:messages, messages} = Process.info(self(), :messages)

    assert [:released, {:push_config, response}, {:send_command, command, _}] =
             Enum.filter(messages, fn
               :released -> true
               {:push_config, _} -> true
               {:send_command, _, _} -> true
               _ -> false
             end)

    assert Jason.decode!(command.payload_json)["config_hash"] ==
             Jason.decode!(response.config_json)["mapper"]["config_hash"]
  end

  @tag :mapper_seeds
  test "a run records deliveries and credential use only once its configuration was sent", %{
    agent_id: collector,
    actor: actor
  } do
    partition = "example-#{Ash.UUID.generate()}"

    Ash.create!(
      Agent,
      %{
        uid: collector,
        name: "Example collector",
        host: "192.0.2.202",
        port: 50_051,
        metadata: %{"partition_id" => partition}
      },
      action: :register_connected,
      actor: actor
    )

    [job_secret, device_secret, unifi_secret, broken_secret] =
      for {name, provider} <- [
            {"job", "snmp"},
            {"device", "snmp"},
            {"controller", "unifi"},
            {"broken", "mikrotik"}
          ] do
        Ash.create!(
          NetworkCredentialSecret,
          %{
            name: "Example #{name} #{partition}",
            provider: provider,
            credential_kind: :opaque,
            secret_payload: "example-#{name}"
          },
          action: :create,
          actor: actor
        )
      end

    Repo.query!(
      "UPDATE platform.network_credential_secrets SET encrypted_secret_payload = 'AAAA' WHERE id = $1",
      [Ecto.UUID.dump!(broken_secret.id)]
    )

    device =
      Ash.create!(
        Device,
        %{uid: "sr:" <> Ash.UUID.generate(), partition: partition, ip: "192.0.2.88"},
        action: :create,
        actor: actor
      )

    Ash.create!(
      DeviceSNMPCredential,
      %{device_id: device.uid, version: :v2c, credential_secret_id: device_secret.id},
      action: :create,
      actor: actor
    )

    outcomes = fn secret ->
      secret.id
      |> CredentialSecretResolutionAudit.list_for_secret!(actor: actor)
      |> Enum.map(& &1.outcome)
    end

    uses = fn -> Enum.map([job_secret, device_secret, unifi_secret], outcomes) end

    job =
      Ash.create!(
        MapperJob,
        %{
          name: "Example edit #{partition}",
          partition: partition,
          discovery_mode: :snmp_api,
          snmp_credential_secret_id: job_secret.id,
          options: %{"seed_query" => ~s(in:devices hostname:"unused-#{partition}.example.com")}
        },
        action: :create,
        actor: actor
      )

    Ash.create!(MapperSeed, %{mapper_job_id: job.id, seed: "192.0.2.87"},
      action: :create,
      actor: actor
    )

    for {resource, secret} <- [
          {MapperUnifiController, %{credential_secret_id: unifi_secret.id}},
          {MapperMikrotikController,
           %{username: "example", credential_secret_id: broken_secret.id}}
        ] do
      controller = %{mapper_job_id: job.id, name: "Example", base_url: "https://192.0.2.203"}
      Ash.create!(resource, Map.merge(controller, secret), action: :create, actor: actor)
    end

    instance =
      Ash.create!(
        ConfigInstance,
        %{
          config_type: :bumblebee,
          partition: partition,
          agent_id: collector,
          compiled_config: %{"enabled" => false},
          source_ids: []
        },
        action: :create,
        actor: actor
      )

    deliveries = fn -> Ash.get!(ConfigInstance, instance.id, actor: actor).delivery_count end

    TestSupport.drain_dependency_dispatcher_tasks()
    metadata = %{partition_id: partition, capabilities: ["mapper"]}
    {session, _} = start_control_session(collector, self(), metadata)
    uuid = Ecto.UUID.dump!(job.id)

    # The selection and then the compiler each read the seeds and both
    # controller tables, so the third read is the selection's last and the sixth
    # is the compiler's.
    edits = [
      {3, "UPDATE platform.mapper_jobs SET concurrency = 4 WHERE id = $1"},
      {6,
       "UPDATE platform.mapper_unifi_controllers SET insecure_skip_verify = true WHERE mapper_job_id = $1"},
      {6,
       "UPDATE platform.mapper_mikrotik_controllers SET updated_at = updated_at + interval '1 second' WHERE mapper_job_id = $1"},
      {6, "UPDATE platform.mapper_jobs SET concurrency = 3 WHERE id = $1"},
      {6, "UPDATE platform.mapper_job_seeds SET seed = '192.0.2.88' WHERE mapper_job_id = $1"},
      {6, "UPDATE platform.mapper_jobs SET enabled = false WHERE id = $1"}
    ]

    for {last_read, edit} <- edits do
      current = Ash.get!(MapperJob, job.id, actor: actor)
      reads = edit_after_read(last_read, edit, uuid)
      assert {:error, {:seed_selection, message}} = MapperRun.dispatch(current, actor: actor)
      assert :atomics.get(reads, 1) >= last_read
      assert message =~ "job changed"
      assert ConfigCache.get(:mapper, partition, collector) == :miss
      assert deliveries.() == 0
      assert uses.() == [[], [], []]
      refute_received {:push_config, _}
      refute_received {:send_command, _, _}
    end

    assert outcomes.(broken_secret) == List.duplicate(:failed, 5)

    Repo.query!("UPDATE platform.mapper_jobs SET enabled = true WHERE id = $1", [uuid])
    current = Ash.get!(MapperJob, job.id, actor: actor)
    ConfigCache.put(:mapper, partition, collector, %{config: %{}, hash: "outdated"})
    assert {:ok, _} = MapperRun.dispatch(current, actor: actor)
    assert_received {:push_config, response}
    assert deliveries.() == 0
    assert uses.() == [[], [], []]
    assert outcomes.(broken_secret) == List.duplicate(:failed, 6)

    assert [%{"concurrency" => 3}] =
             Jason.decode!(response.config_json)["mapper"]["scheduled_jobs"]

    assert_received {:send_command, command, _}
    payload = Jason.decode!(command.payload_json)
    assert payload["seeds"] == ["192.0.2.88"]

    assert {:ok, polled} = ConfigServer.get_config(:mapper, partition, collector, actor: actor)
    assert polled.config["config_hash"] == payload["config_hash"]
    assert uses.() == List.duplicate([:success], 3)

    stop_control_session(partition, collector, session)
    version = response.config_version

    reporting = Map.put(metadata, :reports_config_delivery, true)

    # The broken controller's failed row is always written on its own.
    for {delivery, total} <- [held: 0, sent: 1] do
      {reporter, _} = start_control_session(collector, self(), reporting, delivery: delivery)
      inserts = count_audit_inserts()
      assert {:ok, _} = MapperRun.dispatch(current, actor: actor)
      assert :counters.get(inserts, 1) == 1 + total
      assert_received {:push_config, %{config_version: ^version}}
      assert deliveries.() == total
      assert uses.() == List.duplicate(List.duplicate(:success, 1 + total), 3)
      stop_control_session(partition, collector, reporter)
    end

    assert outcomes.(broken_secret) == List.duplicate(:failed, 9)

    {reporter, _} = start_control_session(collector, self(), reporting, delivery: :sent)
    edit_after_read(6, "UPDATE platform.mapper_jobs SET concurrency = 5 WHERE id = $1", uuid)

    assert {:error, %Invalid{errors: errors}} =
             Ash.update(current, %{}, action: :run_now, actor: actor)

    assert Enum.any?(errors, &(&1.message =~ "job changed"))
    assert deliveries.() == 1
    assert uses.() == List.duplicate([:success, :success], 3)
    assert outcomes.(broken_secret) == List.duplicate(:failed, 10)
    stop_control_session(partition, collector, reporter)

    failed_commands = fn ->
      AgentCommand
      |> Ash.Query.filter(agent_id == ^collector and status == :failed)
      |> Ash.count!(actor: actor)
    end

    assert failed_commands.() == 0
    current = Ash.get!(MapperJob, job.id, actor: actor)

    start_control_session(collector, self(), reporting,
      delivery: :sent,
      disconnect_after_push?: true
    )

    assert {:error, _} = Ash.update(current, %{}, action: :run_now, actor: actor)
    assert failed_commands.() == 1
    assert deliveries.() == 2
    assert uses.() == List.duplicate(List.duplicate(:success, 3), 3)
    assert outcomes.(broken_secret) == List.duplicate(:failed, 11)
  end

  defp mapper_timer(job, age_ms) do
    created = DateTime.add(DateTime.utc_now(), -age_ms, :millisecond)

    %Oban.Job{
      args: %{"job_id" => job.id, "interval" => job.interval},
      inserted_at: created,
      scheduled_at: created
    }
  end

  defp count_audit_inserts do
    inserts = :counters.new(1, [])
    handler = "audit-inserts-#{System.unique_integer([:positive])}"
    test_pid = self()

    :ok =
      :telemetry.attach(
        handler,
        [:service_radar, :repo, :query],
        fn _event, _measurements, %{query: query}, _config ->
          if test_pid in [self() | Process.get(:"$callers", [])] and
               query =~ ~r/^INSERT INTO .*"credential_secret_resolution_audits"/ do
            :counters.add(inserts, 1, 1)
          end
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)
    inserts
  end

  defp edit_after_read(last_read, statement, uuid) do
    reads = :atomics.new(1, [])
    handler = "mapper-edit-#{System.unique_integer([:positive])}"
    test_pid = self()

    :ok =
      :telemetry.attach(
        handler,
        [:service_radar, :repo, :query],
        fn _event, _measurements, %{query: query}, _config ->
          if test_pid in [self() | Process.get(:"$callers", [])] and
               query =~ ~r/"mapper_(job_seeds|unifi_controllers|mikrotik_controllers)"/ and
               :atomics.add_get(reads, 1, 1) == last_read do
            Repo.query!(statement, [uuid])
          end
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)
    reads
  end

  @tag :mapper_seeds
  test "Run now and the scheduled worker name a missing capability of an online collector", %{
    agent_id: collector,
    actor: actor
  } do
    partition = "example-#{Ash.UUID.generate()}"

    Ash.create!(
      Agent,
      %{
        uid: collector,
        name: "Example collector",
        host: "192.0.2.204",
        port: 50_051,
        metadata: %{"partition_id" => partition}
      },
      action: :register_connected,
      actor: actor
    )

    job =
      Ash.create!(
        MapperJob,
        %{
          name: "Example capability #{partition}",
          partition: partition,
          agent_id: collector,
          interval: "7m",
          discovery_mode: :api,
          options: %{"seed_query" => ~s(in:devices hostname:"unused-#{partition}.example.com")}
        },
        action: :create,
        actor: actor
      )

    Ash.create!(MapperSeed, %{mapper_job_id: job.id, seed: "192.0.2.89"},
      action: :create,
      actor: actor
    )

    TestSupport.drain_dependency_dispatcher_tasks()
    start_control_session(collector, self(), %{partition_id: partition, capabilities: ["mtr"]})

    assert {:error, %Invalid{errors: errors}} =
             Ash.update(job, %{}, action: :run_now, actor: actor)

    assert Enum.any?(errors, &(&1.message =~ "does not support discovery"))

    assert {:snooze, delay} = MapperScheduleWorker.perform(mapper_timer(job, 0))
    assert delay in 360..420
    failed = Ash.get!(MapperJob, job.id, actor: actor)
    assert failed.last_run_error =~ "does not support discovery"
    refute_received {:send_command, _, _}
  end

  @tag :mapper_seeds
  test "a mapper command is refused when its collector session was replaced", %{
    agent_id: collector,
    actor: actor
  } do
    partition = "example-#{Ash.UUID.generate()}"
    metadata = %{partition_id: partition, capabilities: ["mapper"]}
    {current, _} = start_control_session(collector, self(), metadata)

    job = %{
      id: Ash.UUID.generate(),
      name: "Example discovery",
      partition: partition,
      agent_id: collector
    }

    run = fn session ->
      AgentCommandBus.run_mapper_job(job,
        seeds: ["192.0.2.45"],
        required_control_session_pid: session
      )
    end

    replaced = spawn(fn -> :ok end)
    assert {:error, :control_session_changed} = run.(replaced)
    refute_received {:send_command, _, _}

    commands =
      AgentCommand |> Ash.Query.filter(agent_id == ^collector) |> Ash.read!(actor: actor)

    assert Enum.map(commands, & &1.status) == [:failed]

    assert {:ok, _} = run.(current)
    assert_received {:send_command, %{command_type: "mapper.run_job"}, _}
  end

  @tag :mapper_seeds
  test "a mapper command names a registry lost after its collector was selected", %{
    agent_id: collector,
    actor: actor
  } do
    partition = "example-#{Ash.UUID.generate()}"

    job = %{
      id: Ash.UUID.generate(),
      name: "Example discovery",
      partition: partition,
      agent_id: collector
    }

    assert {:error, {:agent_offline, ^collector}} =
             AgentCommandBus.run_mapper_job(job, seeds: ["192.0.2.46"])

    start_control_session(collector, self(), %{
      partition_id: partition,
      capabilities: ["mapper"]
    })

    assert {:ok, ^collector, selected, _metadata} =
             AgentCommandBus.lookup_online_agent(partition, collector, "mapper")

    TestSupport.without_process_registry(fn ->
      for opts <- [[], [required_control_session_pid: selected]] do
        assert {:error, :registry_unavailable} =
                 AgentCommandBus.run_mapper_job(job, [seeds: ["192.0.2.46"]] ++ opts)
      end
    end)

    refute_received {:send_command, _, _}

    commands =
      AgentCommand |> Ash.Query.filter(agent_id == ^collector) |> Ash.read!(actor: actor)

    assert commands |> Enum.map(&{&1.status, &1.failure_reason}) |> Enum.sort() == [
             {:failed, "registry_unavailable"},
             {:failed, "registry_unavailable"},
             {:offline, "agent_offline"}
           ]
  end

  test "run_mapper_job honors opts[:agent_id] over nil job.agent_id and fails closed when unavailable",
       %{actor: actor} do
    suffix = Ash.UUID.generate()
    partition = "example-#{suffix}"
    # Alphabetically earlier agent to verify pick_online_agent is never used as fallback.
    other_agent = "agent-00-other-#{suffix}"
    target_agent = "agent-99-target-#{suffix}"

    start_control_session(
      other_agent,
      self(),
      %{partition_id: partition, capabilities: ["mapper"]},
      marker: :other
    )

    {target_pid, _} =
      start_control_session(
        target_agent,
        self(),
        %{partition_id: partition, capabilities: ["mapper"]},
        marker: :target
      )

    job = %{
      id: Ash.UUID.generate(),
      name: "Partition-wide discovery #{suffix}",
      partition: partition,
      agent_id: nil
    }

    assert {:ok, _command_id} =
             AgentCommandBus.run_mapper_job(job,
               agent_id: target_agent,
               seeds: ["192.0.2.50"],
               trigger_source: "sweep"
             )

    assert_receive {:send_command, :target, command, _context}, 1_000
    refute_received {:send_command, :other, _, _}
    payload = Jason.decode!(command.payload_json)
    assert payload["trigger_source"] == "sweep"
    assert payload["seeds"] == ["192.0.2.50"]

    # If target_agent lacks mapper capability, fail closed rather than falling back to other_agent.
    stop_control_session(partition, target_agent, target_pid)

    start_control_session(
      target_agent,
      self(),
      %{partition_id: partition, capabilities: ["sweep"]},
      marker: :no_mapper
    )

    assert {:error, {:agent_capability_missing, ^target_agent, "mapper"}} =
             AgentCommandBus.run_mapper_job(job,
               agent_id: target_agent,
               seeds: ["192.0.2.51"],
               trigger_source: "sweep"
             )

    refute_received {:send_command, :other, _, _}

    # If target_agent is offline, fail closed with {:agent_offline, target_agent}.
    offline_agent = "agent-offline-#{suffix}"

    assert {:error, {:agent_offline, ^offline_agent}} =
             AgentCommandBus.run_mapper_job(job,
               agent_id: offline_agent,
               seeds: ["192.0.2.52"],
               trigger_source: "sweep"
             )

    refute_received {:send_command, :other, _, _}

    failed_commands =
      AgentCommand
      |> Ash.Query.filter(agent_id == ^other_agent)
      |> Ash.read!(actor: actor)

    assert failed_commands == []
  end

  describe "online command agents" do
    test "lists only active control-stream sessions", %{agent_id: agent_id} do
      {_pid, _metadata} =
        start_control_session(agent_id, self(), %{
          partition_id: "default",
          capabilities: ["mtr"]
        })

      agents = AgentCommandBus.list_online_agents()

      assert Enum.any?(agents, fn agent ->
               agent.agent_id == agent_id and
                 agent.partition_id == "default" and
                 "mtr" in agent.capabilities
             end)
    end

    test "returns gateway-observed control capability and config evidence", %{agent_id: agent_id} do
      fingerprint = String.duplicate("a", 64)

      {_pid, _metadata} =
        start_control_session(
          agent_id,
          self(),
          %{
            partition_id: "default",
            gateway_node: "gateway@policy",
            capabilities: [
              "plugin-host-authority:v1",
              "proxmox-console-policy-binding:v1"
            ],
            config_version: "config-policy-7",
            applied_plugin_assignments: [
              %{
                assignment_id: "assignment-1",
                plugin_id: "proxmox-console",
                assignment_policy_version: 7,
                assignment_policy_fingerprint: fingerprint
              }
            ]
          },
          registry_key: {:agent_control, agent_id, :policy_gateway}
        )

      assert {:ok, evidence} =
               AgentCommandBus.resolve_control_session_evidence(agent_id, "gateway@policy")

      assert evidence.gateway_node == "gateway@policy"
      assert is_pid(evidence.control_session_pid)
      assert evidence.agent_id == agent_id
      assert evidence.config_version == "config-policy-7"
      assert evidence.pending_config_version == nil
      assert "proxmox-console-policy-binding:v1" in evidence.capabilities

      assert [
               %{
                 assignment_id: "assignment-1",
                 assignment_policy_version: 7,
                 assignment_policy_fingerprint: ^fingerprint
               }
             ] = evidence.applied_plugin_assignments
    end

    test "same agent and gateway coexist across partitions and exact dispatch selects the requested principal",
         %{agent_id: agent_id} do
      {farm_pid, _metadata} =
        start_control_session(
          agent_id,
          self(),
          %{partition_id: "farm01", gateway_node: "gateway@shared"},
          registry_key: {:agent_control, agent_id, :shared_gateway},
          marker: :farm
        )

      {tonka_pid, _metadata} =
        start_control_session(
          agent_id,
          self(),
          %{partition_id: "tonka01", gateway_node: "gateway@shared"},
          registry_key: {:agent_control, agent_id, :shared_gateway},
          marker: :tonka
        )

      assert {:ok, %{control_session_pid: ^farm_pid, partition_id: "farm01"}} =
               AgentCommandBus.resolve_control_session_evidence(
                 "farm01",
                 agent_id,
                 "gateway@shared"
               )

      assert {:ok, %{control_session_pid: ^tonka_pid, partition_id: "tonka01"}} =
               AgentCommandBus.resolve_control_session_evidence(
                 "tonka01",
                 agent_id,
                 "gateway@shared"
               )

      assert {:error, {:agent_partition_ambiguous, ^agent_id}} =
               AgentCommandBus.resolve_control_session_evidence(agent_id)

      assert {:ok, _command_id} =
               AgentCommandBus.dispatch(
                 agent_id,
                 "test.partition_bound",
                 %{"partition_id" => "farm01"},
                 required_partition: "tonka01",
                 required_gateway_node: "gateway@shared"
               )

      assert_receive {:send_command, :tonka, %Monitoring.CommandRequest{}, _context}, 1_000
      refute_received {:send_command, :farm, _, _}
    end

    test "an evidence-bound console dispatch never repins to a replacement session", %{
      agent_id: agent_id
    } do
      {original_pid, _metadata} =
        start_control_session(
          agent_id,
          self(),
          %{
            partition_id: "default",
            gateway_node: "gateway@policy",
            capabilities: ["proxmox-console-policy-binding:v1"],
            config_version: "config-policy-7",
            pending_config_version: nil,
            applied_plugin_assignments: []
          },
          registry_key: {:agent_control, agent_id, :original},
          marker: :original
        )

      assert {:ok, evidence} =
               AgentCommandBus.resolve_control_session_evidence(agent_id, "gateway@policy")

      assert evidence.control_session_pid == original_pid
      :ok = GenServer.stop(original_pid, :normal)

      {_replacement_pid, _metadata} =
        start_control_session(
          agent_id,
          self(),
          %{
            partition_id: "default",
            gateway_node: "gateway@policy",
            capabilities: ["proxmox-console-policy-binding:v1"],
            config_version: "config-policy-7",
            pending_config_version: nil,
            applied_plugin_assignments: []
          },
          registry_key: {:agent_control, agent_id, :replacement},
          marker: :replacement
        )

      assert {:error, :control_session_unavailable} =
               AgentCommandBus.send_console_frame(
                 agent_id,
                 %{session_id: "session-1", frame_type: "open"},
                 required_gateway_node: "gateway@policy",
                 required_control_session_pid: evidence.control_session_pid,
                 required_control_evidence: evidence
               )

      refute_receive {:send_console_frame, :replacement, _frame, _evidence}, 50
    end
  end

  describe "command status updates" do
    test "endpoint inventory cache query dispatch uses typed payload and command-scoped response subject",
         %{agent_id: agent_id, actor: actor} do
      {_pid, _metadata} =
        start_control_session(agent_id, self(), %{
          partition_id: "default",
          capabilities: ["endpoint-inventory"]
        })

      assert {:ok, command_id} =
               AgentCommandBus.dispatch_endpoint_inventory_cache_query(agent_id, %{
                 mode: "count",
                 predicate: %{name: "nginx"},
                 stale_threshold_seconds: 3600
               })

      assert_receive {:send_command, %Monitoring.CommandRequest{} = command, context}, 1_000
      assert command.command_type == "endpoint_inventory.cache_query"

      payload = Jason.decode!(command.payload_json)
      response_subject = "agent:commands:#{command.command_id}"

      assert command.command_id == uuid_text(command_id)
      assert payload["schema"] == "serviceradar.endpoint_inventory.query_request.v1"
      assert payload["mode"] == "count"
      assert payload["predicate"] == %{"name" => "nginx"}
      assert payload["stale_threshold_seconds"] == 3600
      assert payload["metadata"]["response_subject"] == response_subject
      assert context.response_subject == response_subject
      assert context.required_capability == "endpoint-inventory"

      command_record = wait_for_status(command_id, :sent, actor)
      assert command_record.command_type == "endpoint_inventory.cache_query"
    end

    test "endpoint inventory dispatch rejects SBOM bytes on command payload", %{
      agent_id: agent_id,
      actor: actor
    } do
      assert {:error, :endpoint_inventory_command_blob_payload_denied} =
               AgentCommandBus.dispatch(agent_id, "endpoint_inventory.cache_query", %{
                 "mode" => "exists",
                 "predicate" => %{"name" => "nginx"},
                 "sbom" => %{"components" => []}
               })

      assert {:error, :endpoint_inventory_command_blob_payload_denied} =
               AgentCommandBus.dispatch(agent_id, "endpoint_inventory.cache_query", %{
                 "mode" => "exists",
                 "metadata" => %{"artifact_json" => %{"components" => []}}
               })

      commands =
        AgentCommand
        |> Ash.Query.filter(
          agent_id == ^agent_id and command_type == "endpoint_inventory.cache_query"
        )
        |> Ash.read!(actor: actor)

      assert commands == []
    end

    test "endpoint inventory cohort cache query rejects target sets over the cap", %{
      agent_id: agent_id
    } do
      assert {:error,
              {:cohort_too_large,
               %{
                 targeted: 2,
                 cap: 1,
                 fallback: fallback
               }}} =
               AgentCommandBus.dispatch_endpoint_inventory_cohort_cache_query(
                 %{predicate: %{name: "nginx"}},
                 agent_ids: [agent_id, "agent-other"],
                 cohort_cap: 1
               )

      assert fallback =~ "SRQL"
    end

    @tag timeout: 120_000
    test "endpoint inventory cohort cache query aggregates command-scoped results", %{
      agent_id: agent_id
    } do
      ensure_status_handler_started()

      second_agent_id = "#{agent_id}-second"
      offline_agent_id = "#{agent_id}-offline"
      query_id = Ecto.UUID.generate()

      {_pid, _metadata} =
        start_control_session(
          agent_id,
          self(),
          %{partition_id: "default", capabilities: ["endpoint-inventory"]},
          auto_result?: true
        )

      {_pid, _metadata} =
        start_control_session(
          second_agent_id,
          self(),
          %{partition_id: "default", capabilities: ["endpoint-inventory"]},
          auto_result?: true
        )

      assert {:ok, cohort} =
               AgentCommandBus.dispatch_endpoint_inventory_cohort_cache_query(
                 %{predicate: %{name: "nginx"}},
                 agent_ids: [agent_id, second_agent_id, offline_agent_id],
                 query_id: query_id,
                 # A CEILING, NOT A LATENCY ASSERTION, and deliberately far above what the
                 # round trip needs. What this test checks is coverage aggregation --
                 # answered vs offline vs expired -- and a result that arrives one
                 # millisecond late does not aggregate differently, it is counted as
                 # `expired` and the assertion reports a coverage bug that is not there.
                 #
                 # This is the second time the value has been raised. 5_000 was already a
                 # bump for "the round trip against remote CNPG", and it still failed with
                 # answered: 0, expired: 2 on a shard that had just ingested 50k devices
                 # into the same CNPG server: results fan out only after provenance
                 # validation AND durable persistence, so the deadline is really a bound on
                 # someone else's write throughput.
                 #
                 # Keep this below the ExUnit timeout. collect returns as soon as
                 # every expected command_id has answered, so a fast run never
                 # waits for this number. 60_000 equalled the default ExUnit
                 # budget and turned a missed fan-out into TimeoutError.
                 timeout_ms: 45_000,
                 cohort_concurrency: 2
               )

      assert cohort.query_id == query_id
      assert cohort.response_subject == AgentCommandPubSub.topic(query_id)
      assert cohort.command_type == "endpoint_inventory.cohort_cache_query"

      assert cohort.coverage == %{
               targeted: 3,
               answered: 2,
               offline: 1,
               expired: 0,
               pending: 0,
               complete?: true
             }

      assert Enum.count(cohort.dispatches, &(&1.status == :dispatched)) == 2
      assert Enum.count(cohort.results) == 2

      assert Enum.all?(
               cohort.results,
               &(&1.response_subject == AgentCommandPubSub.topic(query_id))
             )

      assert Enum.all?(cohort.results, &(&1.payload["match_count"] == 1))
    end

    test "endpoint inventory cohort cache query reports a target whose dispatch outlives its bound",
         %{
           agent_id: agent_id
         } do
      slow_agent_id = "#{agent_id}-slow"

      {_pid, _metadata} =
        start_control_session(
          agent_id,
          self(),
          %{partition_id: "default", capabilities: ["endpoint-inventory"]}
        )

      {_pid, _metadata} =
        start_control_session(
          slow_agent_id,
          self(),
          %{partition_id: "default", capabilities: ["endpoint-inventory"]},
          # Longer than the task bound below, so this reply is still withheld
          # when that bound kills the dispatch.
          reply_delay_ms: 6_000
        )

      assert {:ok, cohort} =
               AgentCommandBus.dispatch_endpoint_inventory_cohort_cache_query(
                 %{predicate: %{name: "nginx"}},
                 agent_ids: [agent_id, slow_agent_id],
                 # Ceiling for the fast target's command write and session call.
                 # 1_000 killed that target on a loaded serial shard while the write
                 # was still running, so it reported the same dispatch_exit as the
                 # withheld target. Stays under the 5s control-session call so the
                 # withheld target is the task kill, not the call returning.
                 dispatch_timeout_ms: 4_000,
                 timeout_ms: 0,
                 cohort_concurrency: 2
               )

      assert [%{status: :failed, reason: {:dispatch_exit, :timeout}}] =
               Enum.filter(cohort.dispatches, &(&1.agent_id == slow_agent_id))

      assert [%{status: :dispatched}] = Enum.filter(cohort.dispatches, &(&1.agent_id == agent_id))
    end

    test "endpoint inventory cache query persists command result lifecycle", %{
      agent_id: agent_id,
      actor: actor
    } do
      ensure_status_handler_started()

      {_pid, _metadata} =
        start_control_session(agent_id, self(), %{
          partition_id: "default",
          capabilities: ["endpoint-inventory"]
        })

      assert {:ok, command_id} =
               AgentCommandBus.dispatch_endpoint_inventory_cache_query(agent_id, %{
                 mode: "exists",
                 predicate: %{name: "nginx"}
               })

      assert_receive {:send_command, %Monitoring.CommandRequest{} = command, _context}, 1_000

      AgentCommandPubSub.broadcast_result(%{
        command_id: command.command_id,
        command_type: command.command_type,
        agent_id: agent_id,
        partition_id: "default",
        success: true,
        message: "done",
        payload: %{
          "matched" => true,
          "match_count" => 1,
          "freshness" => %{"verdict" => "fresh"}
        }
      })

      command_record = wait_for_status(command_id, :completed, actor)
      assert command_record.result_payload["matched"] == true
      assert command_record.result_payload["match_count"] == 1
    end

    test "endpoint inventory force fresh requires permission before dispatch", %{
      agent_id: agent_id,
      actor: actor
    } do
      unauthorized_actor = %{id: "operator-no-force", role: :operator}

      assert {:error, :endpoint_inventory_force_fresh_unauthorized} =
               AgentCommandBus.dispatch_endpoint_inventory_force_fresh_scan(
                 agent_id,
                 %{sources: ["dpkg"]},
                 actor: unauthorized_actor
               )

      commands =
        AgentCommand
        |> Ash.Query.filter(
          agent_id == ^agent_id and command_type == "endpoint_inventory.force_fresh_scan"
        )
        |> Ash.read!(actor: actor)

      assert commands == []
    end

    test "endpoint inventory force fresh is rate limited before dispatch", %{
      agent_id: agent_id,
      actor: actor
    } do
      authorized_actor = %{id: "admin-force-rate", role: :admin}

      assert :ok =
               RateLimiter.check_and_record(
                 :endpoint_inventory_force_fresh_scan,
                 {agent_id, "admin-force-rate"},
                 limit: 1,
                 window_seconds: 60
               )

      assert {:error, {:rate_limited, :endpoint_inventory_force_fresh_scan, retry_after}} =
               AgentCommandBus.dispatch_endpoint_inventory_force_fresh_scan(
                 agent_id,
                 %{sources: ["dpkg"]},
                 actor: authorized_actor,
                 force_fresh_rate_limit: 1,
                 force_fresh_rate_window_seconds: 60
               )

      assert retry_after > 0

      commands =
        AgentCommand
        |> Ash.Query.filter(
          agent_id == ^agent_id and command_type == "endpoint_inventory.force_fresh_scan"
        )
        |> Ash.read!(actor: actor)

      assert commands == []
    end

    test "endpoint inventory force fresh dispatch is capacity limited", %{
      agent_id: agent_id,
      actor: actor
    } do
      {_pid, _metadata} =
        start_control_session(agent_id, self(), %{
          partition_id: "default",
          capabilities: ["endpoint-inventory"]
        })

      authorized_actor = %{id: "admin-force", role: :admin}

      assert {:ok, first_command_id} =
               AgentCommandBus.dispatch_endpoint_inventory_force_fresh_scan(
                 agent_id,
                 %{sources: ["dpkg"]},
                 actor: authorized_actor
               )

      assert {:error, {:agent_busy, :endpoint_inventory_force_fresh_running}} =
               AgentCommandBus.dispatch_endpoint_inventory_force_fresh_scan(
                 agent_id,
                 %{sources: ["rpm"]},
                 actor: authorized_actor
               )

      assert_receive {:send_command, %Monitoring.CommandRequest{} = command, context}, 1_000
      payload = Jason.decode!(command.payload_json)

      assert command.command_type == "endpoint_inventory.force_fresh_scan"
      assert payload["authorized"] == true
      assert payload["sources"] == ["dpkg"]
      assert payload["metadata"]["response_subject"] == "agent:commands:#{command.command_id}"
      assert context.required_capability == "endpoint-inventory"

      _command_record = wait_for_status(first_command_id, :sent, actor)
    end

    test "ack, progress, and result persist lifecycle", %{agent_id: agent_id, actor: actor} do
      ensure_status_handler_started()

      {_pid, _metadata} =
        start_control_session(agent_id, self(), %{
          partition_id: "default",
          capabilities: ["mapper"]
        })

      assert {:ok, command_id} =
               AgentCommandBus.dispatch(agent_id, "test.run", %{payload: "ok"})

      command = wait_for_status(command_id, :sent, actor)
      assert command.agent_id == agent_id

      send(
        StatusHandler,
        {:command_ack,
         %{
           command_id: command_id,
           command_type: "test.run",
           agent_id: agent_id,
           partition_id: "default",
           message: "ack"
         }}
      )

      command = wait_for_status(command_id, :acknowledged, actor)
      assert command.message == "ack"

      send(
        StatusHandler,
        {:command_progress,
         %{
           command_id: command_id,
           command_type: "test.run",
           agent_id: agent_id,
           partition_id: "default",
           message: "running",
           progress_percent: 42
         }}
      )

      command = wait_for_status(command_id, :running, actor)
      assert command.progress_percent == 42

      send(
        StatusHandler,
        {:command_result,
         %{
           command_id: command_id,
           command_type: "test.run",
           agent_id: agent_id,
           partition_id: "default",
           success: true,
           message: "done",
           payload: %{"ok" => true}
         }}
      )

      command = wait_for_status(command_id, :completed, actor)
      assert command.message == "done"
      assert command.result_payload == %{"ok" => true}
    end

    test "status handler normalizes JSON string payloads before persisting", %{
      agent_id: agent_id,
      actor: actor
    } do
      {_pid, _metadata} =
        start_control_session(agent_id, self(), %{
          partition_id: "default",
          capabilities: ["mapper"]
        })

      assert {:ok, command_id} =
               AgentCommandBus.dispatch(agent_id, "test.run", %{payload: "ok"})

      _command = wait_for_status(command_id, :sent, actor)

      progress_payload = Jason.encode!(%{"completed_targets" => 2, "total_targets" => 4})
      result_payload = Jason.encode!(%{"completed_targets" => 4, "failed_targets" => 0})

      assert {:noreply, %{actor: ^actor}} =
               PersistenceWorker.handle_info(
                 {:command_progress,
                  %{
                    command_id: command_id,
                    command_type: "test.run",
                    agent_id: agent_id,
                    partition_id: "default",
                    message: "running",
                    progress_percent: 50,
                    payload: progress_payload
                  }},
                 %{actor: actor}
               )

      _command = wait_for_status(command_id, :running, actor)

      assert {:noreply, %{actor: ^actor}} =
               PersistenceWorker.handle_info(
                 {:command_result,
                  %{
                    command_id: command_id,
                    command_type: "test.run",
                    agent_id: agent_id,
                    partition_id: "default",
                    success: true,
                    message: "done",
                    payload: result_payload
                  }},
                 %{actor: actor}
               )

      command = wait_for_status(command_id, :completed, actor)
      assert command.progress_payload == %{"completed_targets" => 2, "total_targets" => 4}
      assert command.result_payload == %{"completed_targets" => 4, "failed_targets" => 0}

      assert {:ok, %{rows: [["object", "object", "4"]]}} =
               Repo.query(
                 """
                 SELECT
                   jsonb_typeof(progress_payload),
                   jsonb_typeof(result_payload),
                   result_payload->>'completed_targets'
                 FROM platform.agent_commands
                 WHERE command_id::text = $1
                 """,
                 [uuid_text(command.id)]
               )
    end

    test "dispatch tolerates ack before sent status is persisted", %{
      agent_id: agent_id,
      actor: actor
    } do
      ensure_status_handler_started()

      {_pid, _metadata} =
        start_control_session(
          agent_id,
          self(),
          %{partition_id: "farm01", capabilities: ["mtr"]},
          ack_before_reply?: true
        )

      assert {:ok, command_id} =
               AgentCommandBus.dispatch_bulk_mtr(agent_id, ["1.1.1.1"],
                 context: %{"mtr_policy_id" => "policy-ack-race"}
               )

      command = wait_for_status(command_id, :acknowledged, actor)
      assert command.partition_id == "farm01"
      assert command.message == "ack"
    end

    test "blocks mtr dispatches beyond the agent concurrency limit", %{
      agent_id: agent_id,
      actor: actor
    } do
      {_pid, _metadata} =
        start_control_session(agent_id, self(), %{
          partition_id: "default",
          capabilities: ["mtr"]
        })

      assert {:ok, first_command_id} =
               AgentCommandBus.dispatch(agent_id, "mtr.run", %{target: "1.1.1.1"})

      assert {:ok, second_command_id} =
               AgentCommandBus.dispatch(agent_id, "mtr.run", %{target: "8.8.8.8"})

      assert {:error, {:agent_busy, :too_many_concurrent_mtr_traces}} =
               AgentCommandBus.dispatch(agent_id, "mtr.run", %{target: "9.9.9.9"})

      _ = wait_for_status(first_command_id, :sent, actor)
      _ = wait_for_status(second_command_id, :sent, actor)

      commands =
        AgentCommand
        |> Ash.Query.filter(agent_id == ^agent_id and command_type == "mtr.run")
        |> Ash.read!(actor: actor)

      assert length(commands) == 2
      assert Enum.all?(commands, &(&1.status == :sent))
    end

    test "expired active mtr commands do not count toward the concurrency limit", %{
      agent_id: agent_id,
      actor: actor
    } do
      {_pid, _metadata} =
        start_control_session(agent_id, self(), %{
          partition_id: "default",
          capabilities: ["mtr"]
        })

      _stale_one =
        create_mtr_command(actor, agent_id, "1.1.1.1",
          expires_at: DateTime.shift(DateTime.utc_now(), minute: -1),
          status: :sent
        )

      _stale_two =
        create_mtr_command(actor, agent_id, "8.8.8.8",
          expires_at: DateTime.shift(DateTime.utc_now(), minute: -1),
          status: :acknowledged
        )

      assert {:ok, command_id} =
               AgentCommandBus.dispatch(agent_id, "mtr.run", %{target: "9.9.9.9"})

      command = wait_for_status(command_id, :sent, actor)
      assert command.agent_id == agent_id
    end

    test "bulk mtr dispatch normalizes targets and persists queued target rows", %{
      agent_id: agent_id,
      actor: actor
    } do
      {_pid, _metadata} =
        start_control_session(agent_id, self(), %{
          partition_id: "default",
          capabilities: ["mtr"]
        })

      assert {:ok, command_id} =
               AgentCommandBus.dispatch_bulk_mtr(
                 agent_id,
                 [" 1.1.1.1 ", "1.1.1.1", "", "router-a"],
                 protocol: "udp",
                 concurrency: 24,
                 context: %{"mtr_policy_id" => "policy-1"}
               )

      assert_receive {:send_command, %Monitoring.CommandRequest{} = command, context}, 1_000
      assert command.command_type == "mtr.bulk_run"

      payload = Jason.decode!(command.payload_json)

      assert payload["targets"] == ["1.1.1.1", "router-a"]
      assert payload["protocol"] == "udp"
      assert payload["concurrency"] == 24
      assert context["mtr_policy_id"] == "policy-1"

      command = wait_for_status(command_id, :sent, actor)
      command_id_text = uuid_text(command.id)

      assert {:ok, %{rows: [["object", "object"]]}} =
               Repo.query(
                 """
                 SELECT jsonb_typeof(payload), jsonb_typeof(context)
                 FROM platform.agent_commands
                 WHERE command_id::text = $1
                 """,
                 [command_id_text]
               )

      assert {:ok, %{rows: rows}} =
               Repo.query(
                 """
                 SELECT target, status
                 FROM platform.mtr_bulk_job_targets
                 WHERE command_id::text = $1
                 ORDER BY target
                 """,
                 [command_id_text]
               )

      assert rows == [["1.1.1.1", "queued"], ["router-a", "queued"]]
    end

    test "multi-protocol bulk mtr dispatch queues one row per target and protocol", %{
      agent_id: agent_id,
      actor: actor
    } do
      {_pid, _metadata} =
        start_control_session(agent_id, self(), %{
          partition_id: "default",
          capabilities: ["mtr", "mtr_protocol_set"]
        })

      assert {:ok, command_id} =
               AgentCommandBus.dispatch_bulk_mtr(agent_id, ["192.0.2.1", "192.0.2.2"],
                 protocols: ["tcp", "icmp"],
                 tcp_port: 8443
               )

      assert_receive {:send_command, %Monitoring.CommandRequest{} = command, _context}, 1_000

      payload = Jason.decode!(command.payload_json)
      assert payload["protocols"] == ["icmp", "tcp"]
      assert payload["protocol"] == "icmp"
      assert payload["tcp_port"] == 8443

      command = wait_for_status(command_id, :sent, actor)

      assert {:ok, %{rows: rows}} =
               Repo.query(
                 """
                 SELECT target, protocol, status
                 FROM platform.mtr_bulk_job_targets
                 WHERE command_id::text = $1
                 ORDER BY target, protocol
                 """,
                 [uuid_text(command.id)]
               )

      assert rows == [
               ["192.0.2.1", "icmp", "queued"],
               ["192.0.2.1", "tcp", "queued"],
               ["192.0.2.2", "icmp", "queued"],
               ["192.0.2.2", "tcp", "queued"]
             ]

      ensure_status_handler_started()

      send(
        StatusHandler,
        {:command_progress,
         %{
           command_id: uuid_text(command.id),
           command_type: "mtr.bulk_run",
           agent_id: agent_id,
           partition_id: "default",
           message: "running",
           progress_percent: 25,
           payload: %{
             "target_updates" => [
               %{
                 "target" => "192.0.2.1",
                 "protocol" => "tcp",
                 "status" => "completed",
                 "attempt_count" => 1
               }
             ]
           }
         }}
      )

      _command = wait_for_status(command.id, :running, actor)

      expected_rows = [["icmp", "queued"], ["tcp", "completed"]]

      assert wait_for_rows(
               """
               SELECT protocol, status
               FROM platform.mtr_bulk_job_targets
               WHERE command_id::text = $1 AND target = '192.0.2.1'
               ORDER BY protocol
               """,
               [uuid_text(command.id)],
               expected_rows
             ) == expected_rows
    end

    test "multi-protocol bulk mtr to an agent without protocol-set support runs the first protocol",
         %{
           agent_id: agent_id
         } do
      {_pid, _metadata} =
        start_control_session(agent_id, self(), %{partition_id: "default", capabilities: ["mtr"]})

      assert {:ok, _command_id} =
               AgentCommandBus.dispatch_bulk_mtr(agent_id, ["192.0.2.1"],
                 protocols: ["udp", "tcp"]
               )

      assert_receive {:send_command, %Monitoring.CommandRequest{} = command, _context}, 1_000

      payload = Jason.decode!(command.payload_json)
      assert payload["protocols"] == ["udp"]
      assert payload["protocol"] == "udp"
      refute Map.has_key?(payload, "tcp_port")
    end

    test "bulk mtr progress persists multiple target updates", %{
      agent_id: agent_id,
      actor: actor
    } do
      ensure_status_handler_started()

      command =
        create_bulk_mtr_command(actor, agent_id, ["1.1.1.1", "router-a"], status: :acknowledged)

      command_id = uuid_text(command.id)

      send(
        StatusHandler,
        {:command_progress,
         %{
           command_id: command_id,
           command_type: "mtr.bulk_run",
           agent_id: agent_id,
           partition_id: "default",
           message: "running",
           progress_percent: 50,
           payload: %{
             "target_updates" => [
               %{"target" => "1.1.1.1", "status" => "running", "attempt_count" => 1},
               %{
                 "target" => "router-a",
                 "status" => "completed",
                 "attempt_count" => 1,
                 "result_payload" => %{"summary" => "ok"}
               }
             ]
           }
         }}
      )

      _command = wait_for_status(command.id, :running, actor)

      assert {:ok, %{rows: [["object"]]}} =
               Repo.query(
                 """
                 SELECT jsonb_typeof(progress_payload)
                 FROM platform.agent_commands
                 WHERE command_id::text = $1
                 """,
                 [command_id]
               )

      target_sql = """
      SELECT target, status, result_payload
      FROM platform.mtr_bulk_job_targets
      WHERE command_id::text = $1
      ORDER BY target
      """

      expected_rows = [
        ["1.1.1.1", "running", nil],
        ["router-a", "completed", %{"summary" => "ok"}]
      ]

      assert wait_for_rows(target_sql, [command_id], expected_rows) == expected_rows

      send(
        StatusHandler,
        {:command_result,
         %{
           command_id: command_id,
           command_type: "mtr.bulk_run",
           agent_id: agent_id,
           partition_id: "default",
           success: true,
           message: "bulk mtr job completed",
           payload: %{
             "target_updates" => [
               %{"target" => "1.1.1.1", "status" => "completed", "attempt_count" => 1},
               %{"target" => "router-a", "status" => "completed", "attempt_count" => 1}
             ]
           }
         }}
      )

      _command = wait_for_status(command.id, :completed, actor)

      # Command persistence and the MTR consumer have separate owners. Observe
      # the consumer's durable rows before releasing the sandbox transaction.
      completed_rows =
        for [target, _status, payload] <- expected_rows, do: [target, "completed", payload]

      assert wait_for_rows(target_sql, [command_id], completed_rows) == completed_rows
    end

    test "blocks bulk mtr dispatches while another bulk job is active", %{
      agent_id: agent_id
    } do
      {_pid, _metadata} =
        start_control_session(agent_id, self(), %{
          partition_id: "default",
          capabilities: ["mtr"]
        })

      assert {:ok, _command_id} =
               AgentCommandBus.dispatch_bulk_mtr(agent_id, ["1.1.1.1", "1.1.1.2"])

      assert {:error, {:agent_busy, :bulk_mtr_job_running}} =
               AgentCommandBus.dispatch_bulk_mtr(agent_id, ["8.8.8.8"])
    end

    test "expired active bulk mtr commands do not block dispatch", %{
      agent_id: agent_id
    } do
      actor = SystemActor.system(:agent_command_bus_test)

      {_pid, _metadata} =
        start_control_session(agent_id, self(), %{
          partition_id: "default",
          capabilities: ["mtr"]
        })

      create_bulk_mtr_command(actor, agent_id, ["1.1.1.1", "1.1.1.2"],
        expires_at: DateTime.shift(DateTime.utc_now(), minute: -1),
        status: :sent
      )

      assert {:ok, _command_id} =
               AgentCommandBus.dispatch_bulk_mtr(agent_id, ["9.9.9.9"])
    end

    test "automation dispatches bypass the on-demand mtr concurrency limit", %{
      agent_id: agent_id,
      actor: actor
    } do
      {_pid, _metadata} =
        start_control_session(agent_id, self(), %{
          partition_id: "default",
          capabilities: ["mtr"]
        })

      baseline_context = %{"trigger_mode" => "baseline", "target_key" => "device:uid-1"}

      assert {:ok, _} =
               AgentCommandBus.dispatch(agent_id, "mtr.run", %{target: "1.1.1.1"},
                 context: baseline_context,
                 source: :automation
               )

      assert {:ok, _} =
               AgentCommandBus.dispatch(agent_id, "mtr.run", %{target: "8.8.8.8"},
                 context: baseline_context,
                 source: :automation
               )

      assert {:ok, _} =
               AgentCommandBus.dispatch(agent_id, "mtr.run", %{target: "9.9.9.9"},
                 context: baseline_context,
                 source: :automation
               )

      assert {:ok, _} =
               AgentCommandBus.dispatch(agent_id, "mtr.run", %{target: "2.2.2.2"},
                 context: %{"device_uid" => "ui-request"}
               )

      commands =
        AgentCommand
        |> Ash.Query.filter(agent_id == ^agent_id and command_type == "mtr.run")
        |> Ash.read!(actor: actor)

      assert length(commands) == 4
    end
  end

  describe "ad-hoc scan dispatch" do
    setup %{agent_id: agent_id, actor: actor} do
      start_control_session(agent_id, self(), %{
        partition_id: "default",
        capabilities: ["scan.run_adhoc"]
      })

      Device
      |> Ash.Changeset.for_create(
        :create,
        %{
          uid: "sr:" <> Ecto.UUID.generate(),
          hostname: "scan-target.example.com",
          ip: "192.0.2.41"
        },
        actor: actor
      )
      |> Ash.create!()

      :ok
    end

    test "a restricted policy sends the agent inventory addresses only", %{
      agent_id: agent_id,
      actor: actor
    } do
      ScanPolicySettings.create_settings!(%{restrict_to_inventory: true}, actor: actor)

      assert {:error, {:targets_not_in_inventory, ["198.51.100.41"]}} =
               AgentCommandBus.dispatch_adhoc_scan(agent_id, ["192.0.2.41", "198.51.100.41"],
                 actor: actor
               )

      refute_received {:send_command, _command, _context}

      assert {:ok, _command_id} =
               AgentCommandBus.dispatch_adhoc_scan(agent_id, ["192.0.2.41"], actor: actor)

      assert_received {:send_command, %Monitoring.CommandRequest{} = command, _context}
      assert command.command_type == "scan.run_adhoc"
      assert Jason.decode!(command.payload_json)["targets"] == ["192.0.2.41"]
    end

    test "a policy that cannot be read restricts scans to inventory", %{
      agent_id: agent_id,
      actor: actor
    } do
      Repo.query!("ALTER TABLE platform.scan_policy_settings RENAME TO _scan_policy_hidden")

      try do
        assert {:error, {:targets_not_in_inventory, ["198.51.100.41"]}} =
                 AgentCommandBus.dispatch_adhoc_scan(agent_id, ["198.51.100.41"], actor: actor)

        refute_received {:send_command, _command, _context}
      after
        Repo.query!("ALTER TABLE platform._scan_policy_hidden RENAME TO scan_policy_settings")
      end
    end

    test "a deployment that never stored a policy may scan any address", %{
      agent_id: agent_id,
      actor: actor
    } do
      assert {:ok, _command_id} =
               AgentCommandBus.dispatch_adhoc_scan(agent_id, ["198.51.100.41"], actor: actor)

      assert_received {:send_command, %Monitoring.CommandRequest{}, _context}
    end

    test "a stored policy that does not restrict scans allows any address", %{
      agent_id: agent_id,
      actor: actor
    } do
      ScanPolicySettings.create_settings!(%{restrict_to_inventory: false}, actor: actor)

      assert {:ok, _command_id} =
               AgentCommandBus.dispatch_adhoc_scan(agent_id, ["198.51.100.41"], actor: actor)

      assert_received {:send_command, %Monitoring.CommandRequest{} = command, _context}
      assert Jason.decode!(command.payload_json)["targets"] == ["198.51.100.41"]
    end
  end

  describe "push-config delivery" do
    test "scoped pushes reach each capable owner, while unknown ownership retains a fleet push" do
      suffix = System.unique_integer([:positive])
      first = "agent-first-#{suffix}"
      second = "agent-second-#{suffix}"
      outsider = "agent-outside-#{suffix}"
      incapable = "agent-incapable-#{suffix}"

      for {agent, marker, capabilities} <- [
            {first, :first, ["snmp"]},
            {second, :second, ["snmp"]},
            {outsider, :outsider, ["snmp"]},
            {incapable, :incapable, ["sysmon"]}
          ] do
        start_control_session(
          agent,
          self(),
          %{partition_id: "default", capabilities: capabilities},
          marker: marker
        )
      end

      assert :ok = AgentCommandBus.push_config_for_type(:snmp, [first, second, incapable])
      assert_receive {:push_config, :first, %Monitoring.AgentConfigResponse{}}, 1_000
      assert_receive {:push_config, :second, %Monitoring.AgentConfigResponse{}}, 1_000
      refute_received {:push_config, :outsider, _}
      refute_received {:push_config, :incapable, _}

      assert :ok =
               AgentCommandBus.push_config_for_type(:snmp, {:device, "missing-device-#{suffix}"})

      assert_receive {:push_config, :first, %Monitoring.AgentConfigResponse{}}, 1_000
      assert_receive {:push_config, :second, %Monitoring.AgentConfigResponse{}}, 1_000
      assert_receive {:push_config, :outsider, %Monitoring.AgentConfigResponse{}}, 1_000
      refute_received {:push_config, :incapable, _}
    end

    test "pushes config over control stream", %{agent_id: agent_id} do
      {_pid, _metadata} = start_control_session(agent_id, self(), %{partition_id: "default"})

      assert :ok = AgentCommandBus.push_config(agent_id)

      assert_receive {:push_config, %Monitoring.AgentConfigResponse{} = response}, 1_000
      assert is_binary(response.config_version)
    end

    test "returns only the exit reason when the control session exits during push", %{
      agent_id: agent_id
    } do
      metadata = %{agent_id: agent_id, partition_id: "default"}

      name =
        ProcessRegistry.via(
          {:agent_control, "default", agent_id, node()},
          metadata
        )

      {:ok, pid} = CrashingControlSession.start(name: name)

      on_exit(fn ->
        if Process.alive?(pid), do: Process.exit(pid, :kill)
      end)

      assert wait_for_control_session("default", agent_id, pid)
      # The pushed config carries device credentials and callers log this
      # error, so the GenServer.call request must not come back inside it.
      assert {:error, {:control_session_exit, :shutdown}} = AgentCommandBus.push_config(agent_id)
      refute Process.alive?(pid)
    end
  end

  describe "camera relay dispatch" do
    test "sends the discovering assignment to the agent, never a stream address, and stores neither",
         %{agent_id: agent_id, actor: actor} do
      advertise_capabilities!(agent_id, ["camera_source_resolution"])
      {_pid, _metadata} = start_control_session(agent_id, self(), %{partition_id: "default"})

      assert {:ok, command_id} =
               AgentCommandBus.start_camera_relay(
                 agent_id,
                 # A caller-supplied address is never forwarded. Invented credentials.
                 "relay-1"
                 |> start_payload()
                 |> Map.put(
                   :source_url,
                   "rtsps://viewer:hunter2@camera01.example.com:7441/AbCdEf0123TokenXyz"
                 ),
                 camera_profile_fetcher: profile_fetcher(@relay_source_id, @relay_profile_id)
               )

      assert_receive {:send_command, %Monitoring.CommandRequest{} = command, context}, 1_000
      assert command.command_type == "camera.open_relay"

      payload = Jason.decode!(command.payload_json)

      assert payload["source_resolver"] == %{
               "plugin_assignment_id" => @relay_assignment_id,
               "vendor_camera_id" => "invented-cam-01",
               "vendor_profile_id" => "high"
             }

      refute Map.has_key?(payload, "source_url")
      refute Map.has_key?(payload, "plugin_assignment_id")
      assert payload["relay_session_id"] == "relay-1"
      assert payload["lease_token"] == "lease-relay-1"
      assert payload["rtsp_transport"] == "tcp"
      assert payload["codec_hint"] == "h264"
      refute Map.has_key?(payload, "insecure_skip_verify")

      assert context.relay_session_id == "relay-1"
      assert context.camera_source_id == @relay_source_id
      assert context.stream_profile_id == @relay_profile_id

      stored = wait_for_status(command_id, :sent, actor)
      assert stored.payload["source_resolver"] == payload["source_resolver"]
      assert stored.payload["lease_token"] == "REDACTED"

      for secret <- ["viewer", "hunter2", "AbCdEf0123TokenXyz", "camera01.example.com"] do
        refute command.payload_json =~ secret
        refute inspect({stored.payload, stored.context}) =~ secret
      end
    end

    test "does not dispatch to an agent that does not advertise camera_source_resolution", %{
      agent_id: agent_id
    } do
      {_pid, _metadata} = start_control_session(agent_id, self(), %{partition_id: "default"})

      for capabilities <- [nil, ["credential_broker_resolve_by_binding"]] do
        if capabilities, do: advertise_capabilities!(agent_id, capabilities)

        assert {:error, "agent_upgrade_required"} =
                 AgentCommandBus.start_camera_relay(agent_id, start_payload("relay-old-agent"),
                   camera_profile_fetcher: profile_fetcher(@relay_source_id, @relay_profile_id)
                 )
      end

      refute_received {:send_command, _command, _context}

      assert %{rows: [[0]]} =
               Repo.query!(
                 "SELECT count(*) FROM platform.agent_commands WHERE agent_id = $1",
                 [agent_id]
               )
    end

    test "prefers the assigned gateway control stream", %{agent_id: agent_id} do
      advertise_capabilities!(agent_id, ["camera_source_resolution"])

      start_control_session(
        agent_id,
        self(),
        %{partition_id: "default", gateway_node: "gateway-a"},
        registry_key: {:agent_control, agent_id, :gateway_a},
        marker: :gateway_a
      )

      start_control_session(
        agent_id,
        self(),
        %{partition_id: "default", gateway_node: "gateway-b"},
        registry_key: {:agent_control, agent_id, :gateway_b},
        marker: :gateway_b
      )

      assert {:ok, _command_id} =
               AgentCommandBus.start_camera_relay(agent_id, start_payload("relay-gateway"),
                 required_gateway_node: "gateway-b",
                 camera_profile_fetcher: profile_fetcher(@relay_source_id, @relay_profile_id)
               )

      assert_receive {:send_command, :gateway_b, %Monitoring.CommandRequest{} = command,
                      _context},
                     1_000

      assert command.command_type == "camera.open_relay"
      refute_received {:send_command, :gateway_a, _, _}
    end

    test "does not fall back to another gateway when a route is required", %{agent_id: agent_id} do
      advertise_capabilities!(agent_id, ["camera_source_resolution"])

      start_control_session(
        agent_id,
        self(),
        %{partition_id: "default", gateway_node: "gateway-a"},
        registry_key: {:agent_control, agent_id, :gateway_a},
        marker: :gateway_a
      )

      assert {:error, {:agent_offline, ^agent_id}} =
               AgentCommandBus.start_camera_relay(
                 agent_id,
                 start_payload("relay-required-gateway"),
                 required_gateway_node: "gateway-b",
                 camera_profile_fetcher: profile_fetcher(@relay_source_id, @relay_profile_id)
               )

      refute_received {:send_command, :gateway_a, _, _}
    end

    test "sends a typed camera close relay command", %{agent_id: agent_id} do
      {_pid, _metadata} = start_control_session(agent_id, self(), %{partition_id: "default"})

      assert {:ok, _command_id} =
               AgentCommandBus.stop_camera_relay(agent_id, %{
                 relay_session_id: "relay-1",
                 reason: "viewer disconnected"
               })

      assert_receive {:send_command, %Monitoring.CommandRequest{} = command, context}, 1_000
      assert command.command_type == "camera.close_relay"

      payload = Jason.decode!(command.payload_json)

      assert payload["relay_session_id"] == "relay-1"
      assert payload["reason"] == "viewer disconnected"
      assert context.relay_session_id == "relay-1"
    end
  end

  describe "netperf.run dispatch and :netperf config push" do
    test "rejects viewer actor and self-targeted responder before persistence", %{
      agent_id: agent_id,
      actor: actor
    } do
      viewer = %{id: Ash.UUID.generate(), role: :viewer}

      assert {:error, :netperf_run_unauthorized} =
               AgentCommandBus.dispatch_netperf_run(
                 agent_id,
                 %{
                   responder_agent_id: "agent-hub-1",
                   target_address: "198.51.100.1"
                 },
                 actor: viewer
               )

      assert {:error, :netperf_self_target_forbidden} =
               AgentCommandBus.dispatch_netperf_run(
                 agent_id,
                 %{
                   responder_agent_id: agent_id,
                   target_address: "198.51.100.1"
                 },
                 actor: %{id: Ash.UUID.generate(), role: :operator}
               )

      assert {:error, :netperf_omit_not_less_than_duration} =
               AgentCommandBus.dispatch_netperf_run(
                 agent_id,
                 %{
                   responder_agent_id: "agent-hub-1",
                   target_address: "198.51.100.1",
                   duration_sec: 2,
                   omit_sec: 5
                 },
                 actor: %{id: Ash.UUID.generate(), role: :operator}
               )

      commands =
        AgentCommand
        |> Ash.Query.filter(agent_id == ^agent_id and command_type == "netperf.run")
        |> Ash.read!(actor: actor)

      assert commands == []
    end

    test "enforces netperf capability, single-flight capacity even under :automation, and verifies signed permit_b64",
         %{
           agent_id: agent_id,
           actor: actor
         } do
      ensure_status_handler_started()
      operator = %{id: Ash.UUID.generate(), role: :operator}
      no_cap_agent = "#{agent_id}-nocap"

      {_pid, _metadata} =
        start_control_session(no_cap_agent, self(), %{
          partition_id: "default",
          capabilities: ["mtr"]
        })

      assert {:error, {:agent_capability_missing, ^no_cap_agent, "netperf"}} =
               AgentCommandBus.dispatch_netperf_run(
                 no_cap_agent,
                 %{
                   responder_agent_id: "agent-hub-1",
                   target_address: "198.51.100.1"
                 },
                 actor: operator
               )

      {_pid, _metadata} =
        start_control_session(agent_id, self(), %{
          partition_id: "default",
          capabilities: ["netperf"]
        })

      {:ok, issuer_key} = IssuerKey.configured()

      assert {:ok, command_id} =
               AgentCommandBus.dispatch_netperf_run(
                 agent_id,
                 %{
                   responder_agent_id: "agent-hub-1",
                   target_address: "198.51.100.1",
                   protocol: "udp",
                   direction: "bidirectional",
                   duration_sec: 120,
                   omit_sec: 10,
                   parallel: 32,
                   bandwidth_bps: 99_999_999_999
                 },
                 actor: operator
               )

      # Second concurrent netperf.run is rejected even if source: :automation is passed.
      assert {:error, {:agent_busy, :netperf_run_running}} =
               AgentCommandBus.dispatch_netperf_run(
                 agent_id,
                 %{
                   responder_agent_id: "agent-hub-2",
                   target_address: "198.51.100.2"
                 },
                 actor: operator,
                 source: :automation
               )

      assert_receive {:send_command, %Monitoring.CommandRequest{} = command, _context}, 1_000
      assert command.command_type == "netperf.run"
      payload = Jason.decode!(command.payload_json)
      assert payload["responder_agent_id"] == "agent-hub-1"
      assert payload["protocol"] == "udp"
      assert payload["direction"] == "bidirectional"
      # Safety bounds clamped on dispatch.
      assert payload["duration_sec"] == 30
      assert payload["omit_sec"] == 5
      assert payload["parallel"] == 8
      assert payload["bandwidth_bps"] == 10_000_000_000

      permit_bytes = Base.decode64!(payload["permit_b64"])
      permit = NetperfPermitV1.decode(permit_bytes)
      assert permit.sender_agent_id == agent_id
      assert permit.responder_agent_id == "agent-hub-1"
      assert NetperfPermitSigning.verify(permit, issuer_key.public_key)

      AgentCommandPubSub.broadcast_result(%{
        command_id: command.command_id,
        command_type: command.command_type,
        agent_id: agent_id,
        partition_id: "default",
        success: true,
        message: "netperf ok",
        payload: %{"bits_per_second" => 48_500_000.0}
      })

      command_record = wait_for_status(command_id, :completed, actor)
      assert command_record.result_payload["bits_per_second"] == 48_500_000.0
    end

    test "push_config_for_type(:netperf, :all_online) pushes only to sessions advertising netperf",
         %{
           agent_id: agent_id
         } do
      netperf_agent = "#{agent_id}-np"
      other_agent = "#{agent_id}-other"

      {_pid1, _m1} =
        start_control_session(
          netperf_agent,
          self(),
          %{partition_id: "default", capabilities: ["netperf"]},
          marker: :netperf
        )

      {_pid2, _m2} =
        start_control_session(
          other_agent,
          self(),
          %{partition_id: "default", capabilities: ["sweep"]},
          marker: :other
        )

      assert :ok = AgentCommandBus.push_config_for_type(:netperf, :all_online)
      assert_receive {:push_config, :netperf, %Monitoring.AgentConfigResponse{}}, 2_000
      refute_receive {:push_config, :other, _}, 200
    end

    test "dispatch_netperf_run resolves responder authority_epoch by default and rejects disabled responders",
         %{
           agent_id: agent_id,
           actor: actor
         } do
      ensure_status_handler_started()
      operator = %{id: Ash.UUID.generate(), role: :operator}
      hub_uid = "#{agent_id}-hub-epoch"

      {:ok, _hub_agent} =
        Agent
        |> Ash.Changeset.for_create(:register, %{uid: hub_uid}, actor: actor)
        |> Ash.create()

      {:ok, responder} =
        ServiceRadar.Monitoring.NetperfResponder
        |> Ash.Changeset.for_create(
          :create,
          %{agent_uid: hub_uid, name: "Hub #{hub_uid}", advertise_address: "198.51.100.30"},
          actor: operator
        )
        |> Ash.create()

      {:ok, responder} =
        responder
        |> Ash.Changeset.for_update(:bump_authority_epoch, %{}, actor: operator)
        |> Ash.update()

      {:ok, responder} =
        responder
        |> Ash.Changeset.for_update(:bump_authority_epoch, %{}, actor: operator)
        |> Ash.update()

      assert responder.authority_epoch == 3

      {_pid, _metadata} =
        start_control_session(agent_id, self(), %{
          partition_id: "default",
          capabilities: ["netperf"]
        })

      {:ok, issuer_key} = IssuerKey.configured()

      assert {:ok, _command_id} =
               AgentCommandBus.dispatch_netperf_run(
                 agent_id,
                 %{
                   responder_agent_id: hub_uid,
                   target_address: "198.51.100.30"
                 },
                 actor: operator
               )

      assert_receive {:send_command, %Monitoring.CommandRequest{} = command, _context}, 1_000
      payload = Jason.decode!(command.payload_json)
      permit = payload["permit_b64"] |> Base.decode64!() |> NetperfPermitV1.decode()

      assert permit.authority_epoch == 3
      assert NetperfPermitSigning.verify(permit, issuer_key.public_key)

      AgentCommandPubSub.broadcast_result(%{
        command_id: command.command_id,
        command_type: command.command_type,
        agent_id: agent_id,
        partition_id: "default",
        success: true,
        message: "netperf ok",
        payload: %{}
      })

      _completed = wait_for_status(command.command_id, :completed, actor)

      # An explicit authority_epoch above the responder epoch would outlive a later
      # bump_authority_epoch fence, so it is rejected and nothing is dispatched.
      for ahead_epoch <- [4, "7"] do
        assert {:error, :authority_epoch_ahead_of_responder} =
                 AgentCommandBus.dispatch_netperf_run(
                   agent_id,
                   %{
                     responder_agent_id: hub_uid,
                     target_address: "198.51.100.30",
                     authority_epoch: ahead_epoch
                   },
                   actor: operator
                 )
      end

      refute_receive {:send_command, _, _}, 100

      # An explicit authority_epoch equal to the responder epoch is accepted.
      assert {:ok, _command_id} =
               AgentCommandBus.dispatch_netperf_run(
                 agent_id,
                 %{
                   responder_agent_id: hub_uid,
                   target_address: "198.51.100.30",
                   authority_epoch: "3"
                 },
                 actor: operator
               )

      assert_receive {:send_command, %Monitoring.CommandRequest{} = override_cmd, _context},
                     1_000

      override_payload = Jason.decode!(override_cmd.payload_json)

      override_permit =
        override_payload["permit_b64"] |> Base.decode64!() |> NetperfPermitV1.decode()

      assert override_permit.authority_epoch == 3
      assert NetperfPermitSigning.verify(override_permit, issuer_key.public_key)

      # Invalid, zero/negative, out-of-range, and malformed authority_epoch overrides are rejected.
      for bad_epoch <- [
            0,
            -1,
            "0",
            "-2",
            "abc",
            "3foo",
            1.5,
            true,
            %{},
            0xFFFF_FFFF_FFFF_FFFF + 1
          ] do
        assert {:error, :invalid_authority_epoch} =
                 AgentCommandBus.dispatch_netperf_run(
                   agent_id,
                   %{
                     responder_agent_id: hub_uid,
                     target_address: "198.51.100.30",
                     authority_epoch: bad_epoch
                   },
                   actor: operator
                 )
      end

      refute_receive {:send_command, _, _}, 100

      {:ok, _disabled} =
        responder
        |> Ash.Changeset.for_update(:disable, %{}, actor: operator)
        |> Ash.update()

      assert {:error, :netperf_responder_disabled} =
               AgentCommandBus.dispatch_netperf_run(
                 agent_id,
                 %{
                   responder_agent_id: hub_uid,
                   target_address: "198.51.100.30"
                 },
                 actor: operator
               )

      # Explicit authority_epoch override MUST NOT bypass disabled NetperfResponder enforcement.
      for override_epoch <- [5, "5"] do
        assert {:error, :netperf_responder_disabled} =
                 AgentCommandBus.dispatch_netperf_run(
                   agent_id,
                   %{
                     responder_agent_id: hub_uid,
                     target_address: "198.51.100.30",
                     authority_epoch: override_epoch
                   },
                   actor: operator
                 )
      end
    end

    test "dispatch_netperf_run rejects non-scalar agent_id and responder_agent_id without raising",
         %{
           agent_id: agent_id
         } do
      operator = %{id: Ash.UUID.generate(), role: :operator}

      assert {:error, :invalid_sender_agent_id} =
               AgentCommandBus.dispatch_netperf_run(
                 %{"unexpected" => "map"},
                 %{responder_agent_id: "agent-hub-1", target_address: "198.51.100.1"},
                 actor: operator
               )

      assert {:error, :responder_agent_id_required} =
               AgentCommandBus.dispatch_netperf_run(
                 agent_id,
                 %{responder_agent_id: ["unexpected", "list"], target_address: "198.51.100.1"},
                 actor: operator
               )
    end
  end

  # Started under the test supervisor, not with start_link. A process linked to
  # the test that started it dies when that test ends -- asynchronously, so the
  # next test could still find the dying pid registered, take the handler to be
  # up, and then `send/2` to a name that had just been unregistered, which
  # raises. ExUnit stops a supervised child before the next test begins, so
  # `whereis` here only ever sees nothing or a process that will stay.
  defp ensure_status_handler_started do
    if is_nil(Process.whereis(ResultCoordinationTaskSupervisor)) do
      start_supervised!(
        {Task.Supervisor, name: ResultCoordinationTaskSupervisor, max_children: 32}
      )
    end

    if is_nil(Process.whereis(StatusHandler)) do
      start_supervised!(StatusHandler)
    end

    :ok
  end

  defp start_control_session(agent_id, test_pid, metadata, opts \\ []) do
    metadata =
      metadata
      |> Map.put_new(:agent_id, agent_id)
      |> Map.put_new(:pending_config_version, nil)

    registry_key =
      opts
      |> Keyword.get(:registry_key)
      |> canonical_test_control_key(metadata.partition_id, agent_id)

    name = ProcessRegistry.via(registry_key, metadata)

    {:ok, pid} =
      TestControlSession.start_link(
        [
          name: name,
          test_pid: test_pid,
          agent_id: agent_id,
          partition_id: metadata.partition_id
        ] ++
          Keyword.take(opts, [
            :ack_before_reply?,
            :auto_result?,
            :delivery,
            :disconnect_after_push?,
            :marker,
            :reply_delay_ms
          ])
      )

    on_exit(fn ->
      if Process.alive?(pid) do
        Process.exit(pid, :normal)
      end
    end)

    assert wait_for_control_session(metadata.partition_id, agent_id, pid)

    {pid, metadata}
  end

  defp canonical_test_control_key(nil, partition_id, agent_id),
    do: {:agent_control, partition_id, agent_id, node()}

  defp canonical_test_control_key(
         {:agent_control, agent_id, registry_node},
         partition_id,
         agent_id
       ),
       do: {:agent_control, partition_id, agent_id, registry_node}

  defp canonical_test_control_key({:agent_control, agent_id}, partition_id, agent_id),
    do: {:agent_control, partition_id, agent_id, node()}

  defp canonical_test_control_key(key, _partition_id, _agent_id), do: key

  defp wait_for_control_session(partition_id, agent_id, pid, attempts \\ 40)

  defp wait_for_control_session(_partition_id, _agent_id, _pid, 0), do: false

  defp wait_for_control_session(partition_id, agent_id, pid, attempts) do
    if Enum.any?(AgentCommandBus.lookup_control_session_entries(partition_id, agent_id), fn
         {^pid, _metadata} -> true
         _entry -> false
       end) do
      true
    else
      Process.sleep(25)
      wait_for_control_session(partition_id, agent_id, pid, attempts - 1)
    end
  end

  defp stop_control_session(partition_id, agent_id, pid) do
    :ok = GenServer.stop(pid)

    assert Enum.any?(1..40, fn _ ->
             Process.sleep(25)
             AgentCommandBus.lookup_control_session_entries(partition_id, agent_id) == []
           end)
  end

  defp create_mtr_command(actor, agent_id, target, opts) do
    expires_at = Keyword.get(opts, :expires_at, DateTime.shift(DateTime.utc_now(), minute: 1))
    status = Keyword.get(opts, :status, :queued)

    {:ok, command} =
      AgentCommand.create_command(
        %{
          command_type: "mtr.run",
          agent_id: agent_id,
          partition_id: "default",
          payload: %{"target" => target},
          ttl_seconds: 60,
          expires_at: expires_at
        },
        actor: actor
      )

    case status do
      :queued ->
        command

      :sent ->
        {:ok, command} = AgentCommand.mark_sent(command, [partition_id: "default"], actor: actor)
        command

      :acknowledged ->
        {:ok, command} = AgentCommand.mark_sent(command, [partition_id: "default"], actor: actor)
        {:ok, command} = AgentCommand.acknowledge(command, [message: "ack"], actor: actor)
        command
    end
  end

  defp create_bulk_mtr_command(actor, agent_id, targets, opts) do
    expires_at = Keyword.get(opts, :expires_at, DateTime.shift(DateTime.utc_now(), minute: 5))
    status = Keyword.get(opts, :status, :queued)

    {:ok, command} =
      AgentCommand.create_command(
        %{
          command_type: "mtr.bulk_run",
          agent_id: agent_id,
          partition_id: "default",
          payload: %{"targets" => targets, "protocol" => "icmp"},
          ttl_seconds: 300,
          expires_at: expires_at
        },
        actor: actor
      )

    case status do
      :queued ->
        command

      :sent ->
        {:ok, command} = AgentCommand.mark_sent(command, [partition_id: "default"], actor: actor)
        command

      :acknowledged ->
        {:ok, command} = AgentCommand.mark_sent(command, [partition_id: "default"], actor: actor)
        {:ok, command} = AgentCommand.acknowledge(command, [message: "ack"], actor: actor)
        command
    end
  end

  # The capability list the agent advertised, as Core persists it on the agent.
  defp advertise_capabilities!(agent_id, capabilities) do
    Repo.query!(
      """
      INSERT INTO platform.ocsf_agents (uid, capabilities) VALUES ($1, $2)
      ON CONFLICT (uid) DO UPDATE SET capabilities = EXCLUDED.capabilities
      """,
      [agent_id, capabilities]
    )
  end

  defp start_payload(relay_session_id) do
    %{
      relay_session_id: relay_session_id,
      camera_source_id: @relay_source_id,
      stream_profile_id: @relay_profile_id,
      lease_token: "lease-#{relay_session_id}"
    }
  end

  defp profile_fetcher(camera_source_id, stream_profile_id) do
    fn ^camera_source_id, ^stream_profile_id ->
      {:ok,
       %{
         vendor_profile_id: "high",
         rtsp_transport: "tcp",
         codec_hint: "h264",
         metadata: %{"source" => "protect-bootstrap", "insecure_skip_verify" => false},
         camera_source: %{
           vendor_camera_id: "invented-cam-01",
           discovery_assignment_id: @relay_assignment_id
         }
       }}
    end
  end

  defp wait_for_status(command_id, expected_status, actor) do
    Enum.reduce_while(1..20, nil, fn _, _ ->
      case AgentCommand.get_by_id(command_id, actor: actor) do
        {:ok, %{status: ^expected_status} = command} ->
          {:halt, command}

        _ ->
          Process.sleep(50)
          {:cont, nil}
      end
    end) || flunk("Expected command #{command_id} to reach status #{inspect(expected_status)}")
  end

  defp wait_for_rows(sql, params, expected_rows) do
    Enum.reduce_while(1..40, nil, fn _, _previous ->
      assert {:ok, %{rows: rows}} = Repo.query(sql, params)

      if rows == expected_rows do
        {:halt, rows}
      else
        Process.sleep(25)
        {:cont, rows}
      end
    end)
  end

  defp uuid_text(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} ->
        uuid

      :error ->
        Ecto.UUID.load!(id)
    end
  end
end
