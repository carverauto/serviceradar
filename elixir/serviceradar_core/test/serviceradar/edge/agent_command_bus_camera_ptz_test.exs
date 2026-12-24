defmodule ServiceRadar.Edge.AgentCommandBusCameraPtzTest do
  use ExUnit.Case, async: false

  alias Monitoring.CameraPtzRequest
  alias ServiceRadar.Edge.AgentCommandBus
  alias ServiceRadar.ProcessRegistry

  setup do
    {:ok, _apps} = Application.ensure_all_started(:horde)

    if !Process.whereis(ProcessRegistry.registry_name()),
      do: Enum.each(ProcessRegistry.child_specs(), &start_supervised!/1)

    %{agent_id: "agent-ptz-#{System.unique_integer([:positive])}"}
  end

  test "finds the control session of an agent that can move cameras", %{agent_id: agent_id} do
    pid = start_control_session!(agent_id, ["camera_ptz"])
    assert {:ok, ^pid} = AgentCommandBus.camera_ptz_control_session(agent_id)
  end

  test "an agent without the capability has to be upgraded", %{agent_id: agent_id} do
    start_control_session!(agent_id, ["camera_snapshot"])

    assert {:error, :agent_upgrade_required} =
             AgentCommandBus.camera_ptz_control_session(agent_id)
  end

  test "an agent that is not connected is offline", %{agent_id: agent_id} do
    assert {:error, :agent_offline} = AgentCommandBus.camera_ptz_control_session(agent_id)
  end

  test "a camera is prepared only when both the agent and its gateway know how", %{
    agent_id: agent_id
  } do
    for {capabilities, gateway, expected} <- [
          {["camera_ptz", "camera_ptz_prepare"], %{forwards_camera_ptz_prepare: true}, :ok},
          {["camera_ptz", "camera_ptz_prepare"], %{}, :agent_upgrade_required},
          {["camera_ptz"], %{forwards_camera_ptz_prepare: true}, :agent_upgrade_required}
        ] do
      agent_id = "#{agent_id}-#{System.unique_integer([:positive])}"
      pid = start_control_session!(agent_id, capabilities, gateway)

      expected = if expected == :ok, do: {:ok, pid}, else: {:error, expected}
      assert AgentCommandBus.camera_ptz_prepare_session(agent_id) == expected
    end
  end

  test "a request to a control session that ended is an error", %{agent_id: agent_id} do
    pid = start_control_session!(agent_id, ["camera_ptz"])
    :ok = Agent.stop(pid)

    assert {:error, :control_session_unavailable} =
             AgentCommandBus.send_camera_ptz_request(pid, %CameraPtzRequest{})
  end

  defp start_control_session!(agent_id, capabilities, gateway \\ %{}) do
    metadata =
      Map.merge(gateway, %{
        agent_id: agent_id,
        partition_id: "partition-a",
        gateway_node: node(),
        capabilities: capabilities
      })

    name = ProcessRegistry.via({:agent_control, "partition-a", agent_id, node()}, metadata)

    pid =
      start_supervised!(%{
        id: agent_id,
        start: {Agent, :start_link, [Map, :new, [], [name: name]]},
        restart: :temporary
      })

    # The registry has applied the registration once it answers this.
    _ = :sys.get_state(ProcessRegistry.registry_name())
    pid
  end
end
