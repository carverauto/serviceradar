defmodule ServiceRadarAgentGateway.ControlStreamCameraPtzTest do
  @moduledoc """
  Camera control frames through an agent's control stream (OpenSpec
  `add-camera-ptz-control`, design D5).
  """

  use ExUnit.Case, async: false

  alias Monitoring.CameraPtzClose
  alias Monitoring.CameraPtzEvent
  alias Monitoring.CameraPtzGotoPreset
  alias Monitoring.CameraPtzHold
  alias Monitoring.CameraPtzMove
  alias Monitoring.CameraPtzOpen
  alias Monitoring.CameraPtzOpened
  alias Monitoring.CameraPtzPreset
  alias Monitoring.CameraPtzRequest
  alias Monitoring.CameraPtzStop
  alias Monitoring.CameraPtzStopped
  alias Monitoring.ControlStreamRequest
  alias Monitoring.ControlStreamResponse
  alias ServiceRadar.Camera.Access
  alias ServiceRadar.Camera.PtzPubSub
  alias ServiceRadar.Camera.PtzSession
  alias ServiceRadar.Camera.PtzTarget
  alias ServiceRadar.Edge.AgentCommandBus
  alias ServiceRadar.Identity.RBAC.AuthorizationContext
  alias ServiceRadar.Identity.RBAC.Cache, as: RBACCache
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

  test "a prepare frame finds an agent that knows it, and reaches it", %{pid: pid, request: request} do
    identity = register!(pid, ["camera_ptz", "camera_ptz_prepare"])
    assert {:ok, ^pid} = AgentCommandBus.camera_ptz_prepare_session(identity.component_id)

    open = %CameraPtzOpen{plugin_assignment_id: "assignment-example", vendor_camera_id: "camera-example"}
    request = %{request | action: {:prepare, open}}
    assert :ok = AgentCommandBus.send_camera_ptz_request(pid, request)

    assert_receive {:stream_reply, %ControlStreamResponse{payload: {:camera_ptz_request, ^request}} = response}
    assert response |> ControlStreamResponse.encode() |> ControlStreamResponse.decode() == response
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

  describe "end-to-end PTZ session through AgentCommandBus and ControlStreamSession" do
    setup do
      if !Process.whereis(PtzSession.Supervisor), do: start_supervised!(PtzSession.Supervisor)
      if !Process.whereis(RBACCache), do: start_supervised!(RBACCache)

      actor_id = "user-ptz-e2e-#{System.unique_integer([:positive])}"

      RBACCache.put(actor_id, %AuthorizationContext{
        permissions: MapSet.new([Access.view_permission(), Access.ptz_permission()]),
        device_group_ids: %{}
      })

      on_exit(fn -> RBACCache.invalidate(actor_id) end)

      %{
        actor: %{
          id: actor_id,
          role: :operator,
          display_name: "Gateway E2E Operator",
          permissions: [Access.view_permission(), Access.ptz_permission()]
        }
      }
    end

    test "opens, moves, holds, presets, stops and releases over the real control stream", %{
      pid: pid,
      actor: actor
    } do
      identity = register!(pid, ["camera_ptz"])
      _ = :sys.get_state(ProcessRegistry.registry_name())

      target = %PtzTarget{
        camera_source_id: Ecto.UUID.generate(),
        agent_id: identity.component_id,
        plugin_assignment_id: "assignment-e2e",
        vendor_camera_id: "camera-e2e",
        ptz_capabilities: %{"pan_tilt" => true, "zoom" => true, "presets" => true},
        device_group_ids: ["group-e2e"]
      }

      test_pid = self()

      assert {:ok, session} =
               PtzSession.open(%{actor: actor}, target.camera_source_id,
                 load_target: fn _id -> {:ok, target} end,
                 record_audit: fn row ->
                   send(test_pid, {:audit, row})
                   {:ok, row}
                 end
               )

      assert_receive {:stream_reply,
                      %ControlStreamResponse{
                        payload:
                          {:camera_ptz_request,
                           %CameraPtzRequest{
                             session_id: ptz_session_id,
                             seq: 1,
                             action:
                               {:open,
                                %CameraPtzOpen{
                                  plugin_assignment_id: "assignment-e2e",
                                  vendor_camera_id: "camera-e2e"
                                }}
                           }}
                      }}

      opened_event = %CameraPtzEvent{
        session_id: ptz_session_id,
        seq: 1,
        event: {:opened, %CameraPtzOpened{presets: [%CameraPtzPreset{id: "1", name: "Entrance"}]}}
      }

      receive_event(pid, opened_event, identity)

      camera_source_id = target.camera_source_id

      assert_receive {:camera_ptz, ^camera_source_id, {:opened, %{presets: [%{id: "1", name: "Entrance"}]}}}

      assert :ok = PtzSession.move(session, %{hold_id: "hold-1", pan: 35, tilt: -15, zoom: 0})

      assert_receive {:stream_reply,
                      %ControlStreamResponse{
                        payload:
                          {:camera_ptz_request,
                           %CameraPtzRequest{
                             session_id: ^ptz_session_id,
                             seq: 2,
                             action: {:move, %CameraPtzMove{hold_id: "hold-1", pan: 35, tilt: -15, zoom: 0}}
                           }}
                      }}

      assert :ok = PtzSession.hold(session, "hold-1")

      assert_receive {:stream_reply,
                      %ControlStreamResponse{
                        payload:
                          {:camera_ptz_request,
                           %CameraPtzRequest{
                             session_id: ^ptz_session_id,
                             seq: 3,
                             action: {:hold, %CameraPtzHold{hold_id: "hold-1"}}
                           }}
                      }}

      assert :ok = PtzSession.stop(session)

      assert_receive {:stream_reply,
                      %ControlStreamResponse{
                        payload:
                          {:camera_ptz_request,
                           %CameraPtzRequest{
                             session_id: ^ptz_session_id,
                             seq: 4,
                             action: {:stop, %CameraPtzStop{}}
                           }}
                      }}

      assert :ok = PtzSession.preset(session, "1")

      assert_receive {:stream_reply,
                      %ControlStreamResponse{
                        payload:
                          {:camera_ptz_request,
                           %CameraPtzRequest{
                             session_id: ^ptz_session_id,
                             seq: 5,
                             action: {:preset, %CameraPtzGotoPreset{preset_id: "1"}}
                           }}
                      }}

      assert :ok = PtzSession.release(session)

      assert_receive {:stream_reply,
                      %ControlStreamResponse{
                        payload:
                          {:camera_ptz_request,
                           %CameraPtzRequest{
                             session_id: ^ptz_session_id,
                             seq: 6,
                             action: {:close, %CameraPtzClose{}}
                           }}
                      }}

      assert PtzSession.controller(camera_source_id) == nil
      assert_receive {:audit, %{event_kind: :control_taken}}
      assert_receive {:audit, %{event_kind: :movement, pan: 35, tilt: -15, reason: "released"}}
      assert_receive {:audit, %{event_kind: :preset, preset_id: "1", preset_name: "Entrance"}}
      assert_receive {:audit, %{event_kind: :control_released, reason: "released"}}
    end

    test "refuses with agent_upgrade_required when the registered agent lacks camera_ptz", %{
      pid: pid,
      actor: actor
    } do
      identity = register!(pid, ["camera_snapshot"])
      _ = :sys.get_state(ProcessRegistry.registry_name())

      target = %PtzTarget{
        camera_source_id: Ecto.UUID.generate(),
        agent_id: identity.component_id,
        plugin_assignment_id: "assignment-old",
        vendor_camera_id: "camera-old",
        ptz_capabilities: %{"pan_tilt" => true, "zoom" => true, "presets" => true},
        device_group_ids: ["group-old"]
      }

      test_pid = self()

      assert {:error, :agent_upgrade_required} =
               PtzSession.open(%{actor: actor}, target.camera_source_id,
                 load_target: fn _id -> {:ok, target} end,
                 record_audit: fn row ->
                   send(test_pid, {:audit, row})
                   {:ok, row}
                 end
               )

      refute_received {:stream_reply, %ControlStreamResponse{payload: {:camera_ptz_request, _}}}
      assert_receive {:audit, %{event_kind: :refused, reason: "agent_upgrade_required"}}
    end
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
