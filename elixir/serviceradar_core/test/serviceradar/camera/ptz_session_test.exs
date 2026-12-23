defmodule ServiceRadar.Camera.PtzSessionTest do
  @moduledoc """
  One operator's control of a camera, against a stand-in for the agent's control
  stream (OpenSpec `add-camera-ptz-control`, camera-ptz-control).
  """

  # The session's supervisors, the PubSub and the permission cache have fixed names.
  use ExUnit.Case, async: false

  import ServiceRadar.Test.CameraPtzFixtures

  alias Monitoring.CameraPtzFailed
  alias Monitoring.CameraPtzOpened
  alias Monitoring.CameraPtzPreset
  alias Monitoring.CameraPtzStopped
  alias ServiceRadar.Camera.PtzPubSub
  alias ServiceRadar.Camera.PtzSession
  alias ServiceRadar.Camera.PtzSession.Server

  setup do
    {:ok, _apps} = Application.ensure_all_started(:phoenix_pubsub)

    if !Process.whereis(ServiceRadar.PubSub),
      do: start_supervised!({Phoenix.PubSub, name: ServiceRadar.PubSub})

    if !Process.whereis(PtzSession.Supervisor), do: start_supervised!(PtzSession.Supervisor)

    %{target: target(), operator: operator!("user-a", "Operator A"), stream: control_stream!()}
  end

  describe "taking control" do
    test "names the camera to the agent, and tells everyone watching", ctx do
      :ok = PtzSession.subscribe(ctx.target.camera_source_id)
      _session = open!(ctx)

      assert_receive {:frame, %{seq: 1, action: {:open, open}}}
      assert open.plugin_assignment_id == ctx.target.plugin_assignment_id
      assert open.vendor_camera_id == ctx.target.vendor_camera_id

      controller = %{user_id: "user-a", name: "Operator A"}
      id = ctx.target.camera_source_id
      assert_receive {:camera_ptz_control, ^id, ^controller}
      assert PtzSession.controller(id) == controller
      assert_receive {:audit, %{event_kind: :control_taken, actor_id: "user-a"}}
    end

    test "is refused when the audit row cannot be written, before the agent hears of it", ctx do
      refuse = fn _row -> {:error, :unwritable} end

      assert {:error, :unavailable} = open(ctx, record_audit: refuse)
      refute_received {:frame, _frame}
      assert PtzSession.controller(ctx.target.camera_source_id) == nil
    end

    test "goes to the first operator until they release it", ctx do
      session = open!(ctx)
      second = %{ctx | operator: operator!("user-b", "Operator B")}

      assert {:error, {:in_use, %{name: "Operator A"}}} = open(second)
      assert_receive {:audit, %{event_kind: :refused, actor_id: "user-b", reason: "in_use"}}

      :ok = PtzSession.subscribe(ctx.target.camera_source_id)
      :ok = PtzSession.release(session)
      assert_receive {:camera_ptz_control, _id, nil}
      assert {:ok, _session} = open(second)
    end

    for {reason, changes} <- [
          camera_retired: [retired_at: ~U[2026-12-01 00:00:00Z]],
          camera_missing: [missing_since: ~U[2026-12-01 00:00:00Z]],
          ptz_unsupported: [ptz_capabilities: nil],
          assignment_not_found: [plugin_assignment_id: nil],
          agent_offline: [agent_id: nil]
        ] do
      test "is refused as #{reason}, with nothing sent", ctx do
        ctx = %{ctx | target: struct!(ctx.target, unquote(Macro.escape(changes)))}
        reason = Atom.to_string(unquote(reason))

        assert {:error, unquote(reason)} = open(ctx)
        assert_receive {:audit, %{event_kind: :refused, reason: ^reason}}
        refute_received {:frame, _frame}
      end
    end

    test "is refused when the agent cannot move cameras", ctx do
      find = fn _agent_id -> {:error, :agent_upgrade_required} end
      assert {:error, :agent_upgrade_required} = open(ctx, find_control_session: find)
    end

    test "is refused as agent_offline when the agent's control stream has just ended", ctx do
      GenServer.stop(ctx.stream)

      assert {:error, :agent_offline} = open(ctx)
      assert_receive {:audit, %{event_kind: :control_taken}}
      assert_receive {:audit, %{event_kind: :control_released, reason: "agent_offline"}}
      assert_receive {:audit, %{event_kind: :refused, reason: "agent_offline"}}
      refute_received {:camera_ptz, _id, _event}
    end

    # Run in this process, which outlives the reply, so nothing else frees the name.
    for refusal <- [:unavailable, :agent_offline] do
      test "frees the camera before it answers #{refusal}", ctx do
        id = ctx.target.camera_source_id
        if unquote(refusal) == :agent_offline, do: GenServer.stop(ctx.stream)
        written = if unquote(refusal) == :unavailable, do: {:error, :unwritable}, else: {:ok, nil}

        {:ok, state} =
          Server.init(%{
            owner: self(),
            actor: ctx.operator,
            controller: %{user_id: "user-a", name: "Operator A"},
            target: ctx.target,
            control_pid: ctx.stream,
            opts: [record_audit: fn _row -> written end]
          })

        :yes = :global.register_name({PtzSession, id}, self())
        assert Server.whereis(id) == self()

        assert {:stop, :normal, {:error, unquote(refusal)}, _state} =
                 Server.handle_call(:take_control, nil, state)

        assert Server.whereis(id) == nil
      end
    end
  end

  describe "permission" do
    test "through a device group needs both keys on that group", ctx do
      [group] = ctx.target.device_group_ids

      for {grants, expected} <- [
            {%{view() => [group], ptz() => [group]}, :ok},
            {%{view() => [group]}, :forbidden},
            {%{ptz() => [group]}, :not_found},
            {%{view() => ["other-group"], ptz() => ["other-group"]}, :not_found}
          ] do
        ctx = %{ctx | operator: operator!("user-scoped", "Scoped", [], grants)}

        case open(ctx) do
          {:ok, session} ->
            assert expected == :ok
            PtzSession.release(session)

          {:error, reason} ->
            assert reason == expected
        end
      end
    end

    test "lost during a hold stops the camera and closes the session", ctx do
      session = opened!(ctx)
      :ok = PtzSession.move(session, move("press-1", pan: -40))
      assert_receive {:frame, %{action: {:move, _move}}}

      operator!("user-a", "Operator A", [view()])

      assert {:error, :forbidden} = PtzSession.hold(session, "press-1")
      assert {:close, _close} = next_action()
      assert_receive {:camera_ptz, _id, {:closed, :forbidden}}
      assert_receive {:audit, %{event_kind: :refused, reason: "forbidden"}}
      assert_receive {:audit, %{event_kind: :movement, reason: "forbidden"}}
      assert_receive {:audit, %{event_kind: :control_released, reason: "forbidden"}}
    end

    test "lost while a move waits for the agent to open sends no move", ctx do
      session = open!(ctx)
      assert next_action(:open)
      :ok = PtzSession.move(session, move("press-1", pan: -40))

      operator!("user-a", "Operator A", [view()])
      agent_event(ctx, 1, {:opened, %CameraPtzOpened{}})

      assert {:close, _close} = next_action()
      assert_receive {:camera_ptz, _id, {:closed, :forbidden}}
      assert_receive {:audit, %{event_kind: :refused, reason: "forbidden"}}
    end

    test "lost while a move waits for the rate limit sends no further move", ctx do
      session = opened!(ctx, timing: [move_interval_ms: 60_000])
      :ok = PtzSession.move(session, move("press-1", pan: -40))
      :ok = PtzSession.move(session, move("press-1", pan: 40))
      assert {:move, %{pan: -40}} = next_action()

      operator!("user-a", "Operator A", [view()])

      # The interval ends now, instead of a minute from now.
      :sys.replace_state(session, &%{&1 | next_move_at: &1.next_move_at - 60_000})
      send(session, :send_pending)

      assert {:close, _close} = next_action()
      assert_receive {:camera_ptz, _id, {:closed, :forbidden}}
      assert_receive {:audit, %{event_kind: :refused, reason: "forbidden"}}
      assert_receive {:audit, %{event_kind: :movement, pan: -40, reason: "forbidden"}}
    end

    test "stopping is never refused or rate-limited, even after permission is withdrawn", ctx do
      session = opened!(ctx, timing: [move_interval_ms: 60_000])
      :ok = PtzSession.move(session, move("press-1", pan: -40))
      :ok = PtzSession.move(session, move("press-1", pan: 40))
      assert {:move, %{pan: -40}} = next_action()

      operator!("user-a", "Operator A", [view()])

      assert :ok = PtzSession.stop(session)
      assert {:stop, %Monitoring.CameraPtzStop{}} = next_action()
      assert_receive {:audit, %{event_kind: :movement, pan: -40, reason: "released"}}
      refute_received {:camera_ptz, _id, {:closed, :forbidden}}
    end
  end

  describe "moving" do
    test "a press is one move, holds and one stop, and one audit row", ctx do
      session = opened!(ctx)
      :ok = PtzSession.move(session, move("press-1", pan: -40, tilt: 10))
      :ok = PtzSession.hold(session, "press-1")
      :ok = PtzSession.stop(session)

      assert next_action() ==
               {:move, %Monitoring.CameraPtzMove{hold_id: "press-1", pan: -40, tilt: 10}}

      assert next_action() == {:hold, %Monitoring.CameraPtzHold{hold_id: "press-1"}}
      assert next_action() == {:stop, %Monitoring.CameraPtzStop{}}

      assert_receive {:audit, %{event_kind: :movement} = row}
      assert %{pan: -40, tilt: 10, zoom: 0, reason: "released"} = row
      assert DateTime.compare(row.ended_at, row.started_at) in [:gt, :eq]
    end

    test "changing direction within a press keeps the strongest speeds", ctx do
      session = opened!(ctx, timing: [move_interval_ms: 0])
      :ok = PtzSession.move(session, move("press-1", pan: 80))
      :ok = PtzSession.move(session, move("press-1", pan: 20, tilt: -60))
      :ok = PtzSession.stop(session)

      assert_receive {:audit, %{event_kind: :movement, pan: 80, tilt: -60}}
    end

    test "waits for the agent to open, and then sends only the latest move", ctx do
      session = open!(ctx)
      assert next_action(:open)
      for pan <- [10, 20, 30], do: :ok = PtzSession.move(session, move("press-1", pan: pan))

      agent_event(ctx, 1, {:opened, %CameraPtzOpened{}})
      assert {:move, %{pan: 30}} = next_action()
    end

    test "a stop is sent at once and discards a move that was waiting", ctx do
      session = opened!(ctx, timing: [move_interval_ms: 60_000])
      :ok = PtzSession.move(session, move("press-1", pan: 10))
      :ok = PtzSession.move(session, move("press-2", pan: 20))
      :ok = PtzSession.stop(session)

      assert {:move, %{pan: 10}} = next_action()
      assert {:stop, _stop} = next_action()
      assert_receive {:audit, %{event_kind: :movement, pan: 10}}
    end

    test "a confirmation after the agent stopped the camera is not sent", ctx do
      session = opened!(ctx)
      :ok = PtzSession.move(session, move("press-1", pan: 10))
      assert {:move, _move} = next_action()

      agent_event(ctx, 2, {:stopped, %CameraPtzStopped{reason: "dead_man", confirmed: false}})

      assert_receive {:camera_ptz, _id, {:stopped, %{reason: :dead_man, confirmed: false}}}
      assert_receive {:audit, %{event_kind: :movement, reason: "dead_man"}}

      :ok = PtzSession.hold(session, "press-1")
      :ok = PtzSession.stop(session)
      assert {:stop, _stop} = next_action()
    end

    test "a late answer to an earlier press does not end the current one", ctx do
      session = opened!(ctx, timing: [move_interval_ms: 0])
      :ok = PtzSession.move(session, move("press-1", pan: 10))
      :ok = PtzSession.stop(session)
      :ok = PtzSession.move(session, move("press-2", pan: 20))

      agent_event(ctx, 3, {:stopped, %CameraPtzStopped{reason: "released", confirmed: true}})
      assert_receive {:camera_ptz, _id, {:stopped, _stopped}}

      :ok = PtzSession.hold(session, "press-2")
      assert [{:move, _}, {:stop, _}, {:move, _}, {:hold, _}] = for(_ <- 1..4, do: next_action())
    end

    test "a late answer to an earlier move of the same press does not end it", ctx do
      session = opened!(ctx, timing: [move_interval_ms: 0])
      :ok = PtzSession.move(session, move("press-1", pan: 10))
      :ok = PtzSession.move(session, move("press-1", pan: 20))

      agent_event(ctx, 2, {:failed, %CameraPtzFailed{failure_class: "timeout"}})
      assert_receive {:camera_ptz, _id, {:failed, :timeout}}

      :ok = PtzSession.hold(session, "press-1")
      assert [{:move, _}, {:move, _}, {:hold, _}] = for(_ <- 1..3, do: next_action())

      agent_event(ctx, 3, {:stopped, %CameraPtzStopped{reason: "dead_man", confirmed: true}})
      assert_receive {:audit, %{event_kind: :movement, pan: 20, reason: "dead_man"}}
    end
  end

  describe "presets" do
    test "home and listed presets are sent, at most one a second", ctx do
      session = open!(ctx)
      assert {:error, :not_ready} = PtzSession.preset(session, "home")
      assert next_action(:open)

      dock = %CameraPtzPreset{id: "3", name: "Loading dock"}
      agent_event(ctx, 1, {:opened, %CameraPtzOpened{presets: [dock]}})

      assert_receive {:camera_ptz, _id, {:opened, opened}}
      assert opened.presets == [%{id: "3", name: "Loading dock"}]
      assert opened.capabilities == ctx.target.ptz_capabilities

      assert {:error, :preset_not_found} = PtzSession.preset(session, "4")
      assert :ok = PtzSession.preset(session, "3")
      assert {:error, :rate_limited} = PtzSession.preset(session, "home")
      assert {:preset, %{preset_id: "3"}} = next_action()

      assert_receive {:audit, %{event_kind: :preset, preset_id: "3", preset_name: "Loading dock"}}
    end

    test "a preset the camera refuses is reported and the session goes on", ctx do
      session = opened!(ctx)
      :ok = PtzSession.preset(session, "home")
      agent_event(ctx, 2, {:failed, %CameraPtzFailed{failure_class: "ptz_not_permitted"}})

      assert_receive {:camera_ptz, _id, {:failed, :ptz_not_permitted}}
      assert :ok = PtzSession.stop(session)
    end
  end

  describe "ending" do
    test "when the operator's process dies, the camera is stopped and freed", ctx do
      :ok = PtzSession.subscribe(ctx.target.camera_source_id)
      test_pid = self()

      {owner, owner_ref} =
        spawn_monitor(fn ->
          {:ok, _session} = open(ctx, [], test_pid)
          send(test_pid, :owning)
          Process.sleep(:infinity)
        end)

      assert_receive :owning
      assert next_action(:open)
      Process.exit(owner, :kill)
      assert_receive {:DOWN, ^owner_ref, :process, ^owner, :killed}

      assert {:close, _close} = next_action()
      assert_receive {:camera_ptz_control, _id, nil}
      assert_receive {:audit, %{event_kind: :control_released, reason: "released"}}
    end

    test "after a time without use", ctx do
      open!(ctx, timing: [idle_ms: 1])
      assert_receive {:camera_ptz, _id, {:closed, :idle}}
      assert next_action(:open)
      assert {:close, _close} = next_action()
    end

    test "when the camera is retired", ctx do
      {:ok, state} = Agent.start_link(fn -> ctx.target end)
      load = fn _id -> {:ok, Agent.get(state, & &1)} end
      open!(ctx, load_target: load, timing: [recheck_ms: 1])

      Agent.update(state, &%{&1 | retired_at: ~U[2026-12-01 00:00:00Z]})
      assert_receive {:camera_ptz, _id, {:closed, :camera_retired}}
      assert next_action(:open)
      assert {:close, _close} = next_action()
    end

    test "when the agent's control stream ends", ctx do
      opened!(ctx)
      GenServer.stop(ctx.stream)
      assert_receive {:camera_ptz, _id, {:closed, :agent_offline}}
    end

    test "when the agent cannot open the camera", ctx do
      open!(ctx)
      agent_event(ctx, 1, {:failed, %CameraPtzFailed{failure_class: "authentication"}})
      assert_receive {:camera_ptz, _id, {:closed, :authentication}}
    end
  end

  test "an event from another agent's control stream is ignored", ctx do
    open!(ctx)
    assert_receive {:frame, %{session_id: session_id, action: {:open, _open}}}

    opened = fn name -> %CameraPtzOpened{presets: [%CameraPtzPreset{id: "1", name: name}]} end
    other = control_stream!()

    for {stream, name} <- [{other, "Forged"}, {ctx.stream, "Gate"}] do
      :ok = PtzPubSub.broadcast_event(event(session_id, 1, {:opened, opened.(name)}), stream)
    end

    assert_receive {:camera_ptz, _id, {:opened, %{presets: [%{name: "Gate"}]}}}
    refute_received {:camera_ptz, _id, {:opened, _other}}
  end
end
