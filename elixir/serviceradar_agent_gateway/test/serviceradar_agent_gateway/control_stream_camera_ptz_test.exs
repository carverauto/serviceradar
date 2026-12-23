defmodule ServiceRadarAgentGateway.ControlStreamCameraPtzTest do
  @moduledoc """
  Camera control frames through an agent's control stream (OpenSpec
  `add-camera-ptz-control`, design D5).
  """

  use ExUnit.Case, async: false

  alias Monitoring.CameraPtzEvent
  alias Monitoring.CameraPtzRequest
  alias Monitoring.CameraPtzStop
  alias Monitoring.CameraPtzStopped
  alias Monitoring.ControlStreamRequest
  alias Monitoring.ControlStreamResponse
  alias ServiceRadar.Camera.PtzPubSub
  alias ServiceRadar.ProcessRegistry
  alias ServiceRadarAgentGateway.ConfigTestHelpers
  alias ServiceRadarAgentGateway.ControlStreamSession

  setup do
    ConfigTestHelpers.put_config!(gateway_id: "gateway-test", domain: "test")
    {:ok, _apps} = Application.ensure_all_started(:horde)
    {:ok, _apps} = Application.ensure_all_started(:phoenix_pubsub)

    if !Process.whereis(ProcessRegistry.registry_name()),
      do: Enum.each(ProcessRegistry.child_specs(), &start_supervised!/1)

    if !Process.whereis(ServiceRadar.PubSub),
      do: start_supervised!({Phoenix.PubSub, name: ServiceRadar.PubSub})

    test_pid = self()

    Application.put_env(:serviceradar_agent_gateway, :control_stream_reply, fn stream, response ->
      send(test_pid, {:stream_reply, response})
      stream
    end)

    Application.put_env(:serviceradar_agent_gateway, :config_sync_rpc, fn _name, _args -> :ok end)

    on_exit(fn ->
      Application.delete_env(:serviceradar_agent_gateway, :control_stream_reply)
      Application.delete_env(:serviceradar_agent_gateway, :config_sync_rpc)
    end)

    session_id = Ecto.UUID.generate()
    :ok = PtzPubSub.subscribe_session(session_id)

    %{
      pid: start_supervised!({ControlStreamSession, stream: nil}),
      request: %CameraPtzRequest{session_id: session_id, seq: 3, action: {:stop, %CameraPtzStop{}}},
      event: %CameraPtzEvent{
        session_id: session_id,
        seq: 3,
        event: {:stopped, %CameraPtzStopped{reason: "released", confirmed: true}}
      }
    }
  end

  test "a request reaches an agent that can move cameras", %{pid: pid, request: request} do
    register!(pid, ["camera_ptz"])

    assert :ok = GenServer.call(pid, {:send_camera_ptz_request, request})

    assert_receive {:stream_reply, %ControlStreamResponse{payload: {:camera_ptz_request, ^request}}}
  end

  test "an agent without the capability gets nothing", %{pid: pid, request: request} do
    register!(pid, ["camera_snapshot"])

    assert {:error, :agent_upgrade_required} =
             GenServer.call(pid, {:send_camera_ptz_request, request})

    refute_received {:stream_reply, %ControlStreamResponse{payload: {:camera_ptz_request, _}}}
  end

  test "an event names the authenticated stream it came from", %{pid: pid, event: event} do
    identity = register!(pid, ["camera_ptz"])
    receive_event(pid, event, identity)
    assert_receive {:camera_ptz_event, ^pid, ^event}
  end

  test "an event before the agent is authenticated goes nowhere", %{pid: pid, event: event} do
    receive_event(pid, event, nil)
    # The stream has handled the event once it answers this.
    _ = :sys.get_state(pid)
    refute_received {:camera_ptz_event, _pid, _event}
  end

  defp receive_event(pid, event, identity) do
    message = %ControlStreamRequest{payload: {:camera_ptz_event, event}}
    ControlStreamSession.handle_message(pid, message, identity)
  end

  defp register!(pid, capabilities) do
    agent_id = "agent-ptz-#{System.unique_integer([:positive])}"

    identity = %{
      component_id: agent_id,
      partition_id: "partition-a",
      component_type: :agent,
      cert_fingerprint_sha256: "fingerprint-#{agent_id}"
    }

    assert :ok =
             ControlStreamSession.register(pid, agent_id, "partition-a", capabilities, identity, nil)

    identity
  end
end
