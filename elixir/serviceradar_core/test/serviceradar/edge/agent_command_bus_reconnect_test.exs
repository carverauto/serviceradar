defmodule ServiceRadar.Edge.AgentCommandBusReconnectTest do
  @moduledoc """
  An agent whose connection was cut off without a close reconnects to another
  gateway while the old one still holds the abandoned session.
  """
  use ExUnit.Case, async: false

  alias Monitoring.CameraPtzRequest
  alias ServiceRadar.Edge.AgentCommandBus
  alias ServiceRadar.ProcessRegistry

  @partition "partition-a"
  @abandoned_gateway "gateway@abandoned"
  @current_gateway "gateway@current"

  defmodule RecordingSession do
    @moduledoc false
    use GenServer

    def start_link(opts) do
      GenServer.start_link(__MODULE__, {opts[:owner], opts[:role]}, name: opts[:name])
    end

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_call(request, _from, {owner, role} = state) do
      send(owner, {:session_call, role, request})
      {:reply, :ok, state}
    end
  end

  setup do
    {:ok, _apps} = Application.ensure_all_started(:horde)
    {:ok, _apps} = Application.ensure_all_started(:phoenix_pubsub)

    if !Process.whereis(ServiceRadar.PubSub),
      do: start_supervised!({Phoenix.PubSub, name: ServiceRadar.PubSub})

    if !Process.whereis(ProcessRegistry.registry_name()),
      do: Enum.each(ProcessRegistry.child_specs(), &start_supervised!/1)

    :ok
  end

  # Registration order must not decide, so each case runs both ways round.
  for order <- [:abandoned_first, :current_first] do
    test "commands go to the newest session (#{order})" do
      %{agent_id: agent_id, current: current} = reconnected_agent!(unquote(order))

      assert {:ok, ^current} = AgentCommandBus.camera_ptz_control_session(agent_id)
      assert {:ok, ^current} = AgentCommandBus.camera_ptz_prepare_session(agent_id)

      request = %CameraPtzRequest{}
      assert :ok = AgentCommandBus.send_camera_ptz_request(current, request)
      assert_receive {:session_call, :current, {:send_camera_ptz_request, ^request}}
      refute_receive {:session_call, :abandoned, _}, 50
    end

    test "named dispatch routes console frames, sweep leases, and lookups to the newest session (#{order})" do
      %{agent_id: agent_id, current: current} = reconnected_agent!(unquote(order))
      frame = %{session_id: "session-1", frame_type: "open"}

      assert :ok =
               AgentCommandBus.send_console_frame(agent_id, frame, required_partition: @partition)

      assert_receive {:session_call, :current, {:send_console_frame, ^frame}}
      refute_receive {:session_call, :abandoned, _}, 50

      assert :ok = AgentCommandBus.push_sweep_lease(agent_id, "group-1", "lease-payload")
      assert_receive {:session_call, :current, {:push_sweep_lease, "group-1", "lease-payload"}}
      refute_receive {:session_call, :abandoned, _}, 50

      assert {:ok, ^agent_id, ^current, %{gateway_node: @current_gateway}} =
               AgentCommandBus.lookup_online_agent(@partition, agent_id, agent_id)
    end

    test "a relay is re-pinned from the abandoned gateway to the current one (#{order})" do
      %{agent_id: agent_id, current: current} = reconnected_agent!(unquote(order))

      assert {:ok, @current_gateway} =
               AgentCommandBus.resolve_control_gateway_node(agent_id, @abandoned_gateway)

      assert {:ok, %{control_session_pid: ^current, gateway_node: @current_gateway}} =
               AgentCommandBus.resolve_control_session_evidence(
                 @partition,
                 agent_id,
                 @abandoned_gateway
               )
    end

    test "preferred gateway breaks ties only between equally new sessions (#{order})" do
      same_time = ~U[2026-01-01 00:05:00.000000Z]

      %{agent_id: agent_id, abandoned: abandoned, current: current} =
        reconnected_agent!(unquote(order), same_time, same_time)

      assert {:ok, @abandoned_gateway} =
               AgentCommandBus.resolve_control_gateway_node(agent_id, @abandoned_gateway)

      assert {:ok, %{control_session_pid: ^abandoned, gateway_node: @abandoned_gateway}} =
               AgentCommandBus.resolve_control_session_evidence(
                 @partition,
                 agent_id,
                 @abandoned_gateway
               )

      assert {:ok, @current_gateway} =
               AgentCommandBus.resolve_control_gateway_node(agent_id, @current_gateway)

      assert {:ok, %{control_session_pid: ^current, gateway_node: @current_gateway}} =
               AgentCommandBus.resolve_control_session_evidence(
                 @partition,
                 agent_id,
                 @current_gateway
               )
    end

    test "required_gateway_node stays a strict filter (#{order})" do
      %{agent_id: agent_id} = reconnected_agent!(unquote(order))
      frame = %{session_id: "session-strict", frame_type: "open"}

      assert {:error, {:agent_offline, ^agent_id}} =
               AgentCommandBus.send_console_frame(agent_id, frame,
                 required_partition: @partition,
                 required_gateway_node: "gateway@missing"
               )

      refute_receive {:session_call, _, _}, 50

      assert :ok =
               AgentCommandBus.send_console_frame(agent_id, frame,
                 required_partition: @partition,
                 required_gateway_node: @abandoned_gateway
               )

      assert_receive {:session_call, :abandoned, {:send_console_frame, ^frame}}
      refute_receive {:session_call, :current, _}, 50
    end

    test "unassigned work goes to the newest session (#{order})" do
      %{agent_id: agent_id, current: current} = reconnected_agent!(unquote(order))

      assert {:ok, ^agent_id, ^current, %{gateway_node: @current_gateway}} =
               AgentCommandBus.pick_online_agent(@partition, agent_id, [])
    end

    test "all-agents listing and sweep fan-out select only the newest session (#{order})" do
      %{agent_id: agent_id, abandoned: abandoned, current: current} =
        reconnected_agent!(unquote(order))

      assert [%{agent_id: ^agent_id, pid: ^current, metadata: %{gateway_node: @current_gateway}}] =
               AgentCommandBus.list_online_agents_for_assignment(@partition, agent_id)

      ordered_pids =
        AgentCommandBus.list_online_agents()
        |> Enum.filter(&(&1.agent_id == agent_id))
        |> Enum.map(& &1.pid)

      assert ordered_pids == [current, abandoned]

      test_pid = self()

      dispatch_fun = fn dispatched_agent_id, command_type, _payload, opts ->
        send(test_pid, {:sweep_dispatch, dispatched_agent_id, command_type, opts})
        {:ok, "cmd-#{dispatched_agent_id}"}
      end

      all_group = %{id: "group-all", partition: @partition, agent_ids: [], agent_id: nil}

      assert {:ok, %{commands: commands, failures: []}} =
               AgentCommandBus.run_sweep_group(all_group,
                 dispatch_fun: dispatch_fun,
                 sweep_dispatch_generation_allocator: fn -> {:ok, "1001"} end
               )

      assert Enum.any?(commands, &(&1.agent_id == agent_id))
      assert_receive {:sweep_dispatch, ^agent_id, "sweep.run_group", all_opts}
      assert all_opts[:required_gateway_node] == @current_gateway

      selected_group = %{
        id: "group-selected",
        partition: @partition,
        agent_ids: [agent_id],
        agent_id: nil
      }

      assert {:ok, %{commands: [%{agent_id: ^agent_id}], failures: []}} =
               AgentCommandBus.run_sweep_group(selected_group,
                 dispatch_fun: dispatch_fun,
                 sweep_dispatch_generation_allocator: fn -> {:ok, "1002"} end
               )

      assert_receive {:sweep_dispatch, ^agent_id, "sweep.run_group", selected_opts}
      assert selected_opts[:required_gateway_node] == @current_gateway

      execution = %{
        id: Ecto.UUID.generate(),
        sweep_group_id: "group-selected",
        agent_id: agent_id
      }

      assert {:ok, _cmd} =
               AgentCommandBus.cancel_sweep_execution(execution, dispatch_fun: dispatch_fun)

      assert_receive {:sweep_dispatch, ^agent_id, "sweep.cancel_group", cancel_opts}
      assert cancel_opts[:required_gateway_node] == @current_gateway
    end
  end

  defp reconnected_agent!(
         order,
         abandoned_at \\ ~U[2026-01-01 00:00:00.000000Z],
         current_at \\ ~U[2026-01-01 00:04:00.000000Z]
       ) do
    agent_id = "agent-reconnect-#{System.unique_integer([:positive])}"
    abandoned = {:abandoned, @abandoned_gateway, abandoned_at}
    current = {:current, @current_gateway, current_at}
    sessions = if order == :abandoned_first, do: [abandoned, current], else: [current, abandoned]

    for {role, gateway, connected_at} <- sessions, into: %{agent_id: agent_id} do
      {role, start_session!(agent_id, role, gateway, connected_at)}
    end
  end

  # The agent id doubles as a capability so that fleet-wide selection sees only
  # this test's agent.
  defp start_session!(agent_id, role, gateway, connected_at) do
    name =
      ProcessRegistry.via({:agent_control, @partition, agent_id, gateway}, %{
        agent_id: agent_id,
        partition_id: @partition,
        gateway_node: gateway,
        forwards_camera_ptz_prepare: true,
        capabilities: [
          "camera_ptz",
          "camera_ptz_prepare",
          "sweep",
          "sweep_cancel",
          "sweep_lease_v1",
          agent_id
        ],
        connected_at: connected_at
      })

    pid =
      start_supervised!(%{
        id: {agent_id, gateway},
        start: {RecordingSession, :start_link, [[name: name, owner: self(), role: role]]}
      })

    _ = :sys.get_state(ProcessRegistry.registry_name())
    pid
  end
end
