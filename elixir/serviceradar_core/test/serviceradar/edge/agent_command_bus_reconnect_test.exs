defmodule ServiceRadar.Edge.AgentCommandBusReconnectTest do
  @moduledoc """
  An agent whose connection was cut off without a close reconnects to another
  gateway while the old one still holds the abandoned session.
  """
  use ExUnit.Case, async: false

  alias ServiceRadar.Edge.AgentCommandBus
  alias ServiceRadar.ProcessRegistry

  @partition "partition-a"
  @abandoned_gateway "gateway@abandoned"
  @current_gateway "gateway@current"

  setup do
    {:ok, _apps} = Application.ensure_all_started(:horde)

    if !Process.whereis(ProcessRegistry.registry_name()),
      do: Enum.each(ProcessRegistry.child_specs(), &start_supervised!/1)

    :ok
  end

  # Registration order must not decide, so each case runs both ways round.
  for order <- [:abandoned_first, :current_first] do
    test "commands go to the newest session (#{order})" do
      %{agent_id: agent_id, current: current} = reconnected_agent!(unquote(order))

      assert {:ok, ^current} = AgentCommandBus.camera_ptz_control_session(agent_id)
    end

    test "a relay is re-pinned from the abandoned gateway to the current one (#{order})" do
      %{agent_id: agent_id} = reconnected_agent!(unquote(order))

      assert {:ok, @current_gateway} =
               AgentCommandBus.resolve_control_gateway_node(agent_id, @abandoned_gateway)
    end

    test "unassigned work goes to the newest session (#{order})" do
      %{agent_id: agent_id, current: current} = reconnected_agent!(unquote(order))

      assert {:ok, ^agent_id, ^current, _metadata} =
               AgentCommandBus.pick_online_agent(@partition, agent_id, [])
    end
  end

  defp reconnected_agent!(order) do
    agent_id = "agent-reconnect-#{System.unique_integer([:positive])}"
    abandoned = {:abandoned, @abandoned_gateway, ~U[2026-01-01 00:00:00.000000Z]}
    current = {:current, @current_gateway, ~U[2026-01-01 00:04:00.000000Z]}
    sessions = if order == :abandoned_first, do: [abandoned, current], else: [current, abandoned]

    for {role, gateway, connected_at} <- sessions, into: %{agent_id: agent_id} do
      {role, start_session!(agent_id, gateway, connected_at)}
    end
  end

  # The agent id doubles as a capability so that fleet-wide selection sees only
  # this test's agent.
  defp start_session!(agent_id, gateway, connected_at) do
    name =
      ProcessRegistry.via({:agent_control, @partition, agent_id, gateway}, %{
        agent_id: agent_id,
        partition_id: @partition,
        gateway_node: gateway,
        capabilities: ["camera_ptz", agent_id],
        connected_at: connected_at
      })

    start_supervised!(%{
      id: {agent_id, gateway},
      start: {Agent, :start_link, [fn -> nil end, [name: name]]}
    })
  end
end
