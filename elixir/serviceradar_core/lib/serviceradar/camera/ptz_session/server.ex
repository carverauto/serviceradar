defmodule ServiceRadar.Camera.PtzSession.Server do
  @moduledoc """
  The process behind `ServiceRadar.Camera.PtzSession`, one per controlled camera.

  Its cluster-wide name is what makes control first come. It never waits for the
  agent or for an audit row: agent events arrive over PubSub, and every row but
  "control taken" is written by a task. A session ends by stopping the camera,
  unless its agent is already gone, in which case the agent has stopped it.
  """

  use GenServer, restart: :temporary

  alias ServiceRadar.Camera.PtzPubSub
  alias ServiceRadar.Camera.PtzSession.Audit
  alias ServiceRadar.Camera.PtzSession.Movement
  alias ServiceRadar.Camera.PtzSession.Protocol
  alias ServiceRadar.Camera.PtzTarget
  alias ServiceRadar.Edge.AgentCommandBus

  @timing %{
    idle_ms: 15_000,
    open_timeout_ms: 10_000,
    # How soon a retired or missing camera, or a changed device group, is noticed.
    recheck_ms: 2_000,
    move_interval_ms: 100,
    preset_interval_ms: 1_000
  }

  # The agent has already ended the session, so there is nothing to close.
  @agent_gone [:agent_offline, :superseded, :session_unknown]

  @spec supervisor() :: module()
  def supervisor, do: Module.concat(__MODULE__, DynamicSupervisor)

  @spec task_supervisor() :: module()
  def task_supervisor, do: Module.concat(__MODULE__, TaskSupervisor)

  @spec whereis(String.t()) :: pid() | nil
  def whereis(camera_source_id) do
    case :global.whereis_name(global_name(camera_source_id)) do
      pid when is_pid(pid) -> pid
      :undefined -> nil
    end
  end

  def start_link(args) do
    name = {:global, global_name(args.target.camera_source_id)}
    GenServer.start_link(__MODULE__, args, name: name)
  end

  defp global_name(camera_source_id), do: {ServiceRadar.Camera.PtzSession, camera_source_id}

  @impl true
  def init(args) do
    session_id = Ash.UUIDv7.generate()
    :ok = PtzPubSub.subscribe_session(session_id)

    {:ok,
     Map.merge(args, %{
       session_id: session_id,
       timing: Map.merge(@timing, Map.new(Keyword.get(args.opts, :timing, []))),
       owner_ref: Process.monitor(args.owner),
       control_ref: nil,
       seq: 0,
       opened: nil,
       pending: nil,
       movement: nil,
       next_move_at: now(),
       next_preset_at: now(),
       idle_timer: nil,
       move_timer: nil,
       recheck_ref: nil
     })}
  end

  @impl true
  def handle_call(:take_control, _from, state) do
    case Audit.write(row(state, %{event_kind: :control_taken}), state.opts) do
      :ok -> open_on_agent(state)
      {:error, _reason} -> {:stop, :normal, {:error, :unavailable}, free_name(state)}
    end
  end

  def handle_call(:controller, _from, state), do: {:reply, state.controller, state}

  def handle_call({:move, move}, _from, state),
    do: as_controller(state, &send_pending(%{touch(&1) | pending: move}))

  def handle_call({:hold, hold_id}, _from, state) do
    as_controller(state, fn
      %{movement: %Movement{hold_id: ^hold_id}} = state ->
        send_frame(touch(state), {:hold, hold_id})

      %{pending: %{hold_id: ^hold_id}} = state ->
        {:ok, touch(state)}

      # The camera already stopped for this press. Only a new move starts another.
      state ->
        {:ok, state}
    end)
  end

  def handle_call({:preset, preset_id}, _from, state),
    do: as_controller(state, &goto_preset(&1, preset_id))

  # No permission check and no limit: stopping is always allowed.
  def handle_call(:stop, _from, %{opened: nil} = state),
    do: {:reply, :ok, %{state | pending: nil}}

  def handle_call(:stop, _from, state) do
    %{state | pending: nil}
    |> send_frame(:stop)
    |> finish_after(:released)
    |> reply()
  end

  def handle_call(:release, _from, state), do: {:stop, :normal, :ok, close(state, :released)}

  @impl true
  def handle_info({:camera_ptz_event, control_pid, event}, %{control_pid: control_pid} = state),
    do: handle_event(Protocol.event(event), event.seq, state)

  def handle_info(:send_pending, %{pending: nil} = state),
    do: {:noreply, %{state | move_timer: nil}}

  # Permission may have been lost while the move waited.
  def handle_info(:send_pending, state) do
    case authorized(%{state | move_timer: nil}, &send_pending/1) do
      {:ok, state} -> {:noreply, state}
      {:error, reason, state} -> stop(state, reason)
    end
  end

  def handle_info({:timeout, timer, :idle}, %{idle_timer: timer} = state), do: stop(state, :idle)
  def handle_info(:open_timeout, %{opened: nil} = state), do: stop(state, :timeout)

  def handle_info(:recheck, state) do
    load_target = Keyword.get(state.opts, :load_target, &PtzTarget.load/1)
    id = state.target.camera_source_id
    task = Task.Supervisor.async_nolink(task_supervisor(), fn -> load_target.(id) end)
    {:noreply, %{state | recheck_ref: task.ref}}
  end

  def handle_info({ref, result}, %{recheck_ref: ref} = state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    rechecked(result, schedule_recheck(state))
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{recheck_ref: ref} = state)
      when is_reference(ref),
      do: {:noreply, schedule_recheck(state)}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{owner_ref: ref, seq: 0} = state),
    do: {:stop, :normal, free_name(state)}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{owner_ref: ref} = state),
    do: stop(state, :released)

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{control_ref: ref} = state),
    do: stop(state, :agent_offline)

  def handle_info(_message, state), do: {:noreply, state}

  defp open_on_agent(state) do
    case send_frame(state, {:open, state.target}) do
      {:ok, state} ->
        # Reports a stream that has ended since, too.
        state = %{state | control_ref: Process.monitor(state.control_pid)}
        PtzPubSub.broadcast_control(state.target.camera_source_id, state.controller)
        Process.send_after(self(), :open_timeout, state.timing.open_timeout_ms)
        {:reply, :ok, state |> touch() |> schedule_recheck()}

      {:error, reason, state} ->
        Audit.write_later([released_row(state, reason)], state.opts)
        {:stop, :normal, {:error, reason}, free_name(state)}
    end
  end

  # Agent events

  defp handle_event({:opened, opened}, _seq, %{opened: nil} = state) do
    opened = Map.update!(opened, :capabilities, &(&1 || state.target.ptz_capabilities))
    notify(state, {:opened, opened})
    handle_info(:send_pending, %{state | opened: opened})
  end

  defp handle_event({:stopped, %{reason: reason} = stopped}, seq, state) do
    notify(state, {:stopped, stopped})

    case reason do
      :superseded -> stop(state, :superseded)
      reason when reason in [:closed, :stream_lost, :shutdown] -> stop(state, :agent_offline)
      reason -> {:noreply, finish_answered(state, seq, reason)}
    end
  end

  defp handle_event({:failed, class}, _seq, %{opened: nil} = state), do: stop(state, class)

  defp handle_event({:failed, :session_unknown}, _seq, state), do: stop(state, :session_unknown)

  defp handle_event({:failed, class}, seq, state) do
    notify(state, {:failed, class})
    {:noreply, finish_answered(state, seq, class)}
  end

  defp handle_event(_event, _seq, state), do: {:noreply, state}

  # An answer to an earlier move must not end the current one.
  defp finish_answered(%{movement: %Movement{last_seq: last_seq}} = state, seq, reason)
       when seq >= last_seq,
       do: finish_movement(state, reason)

  defp finish_answered(state, _seq, _reason), do: state

  defp rechecked({:ok, target}, state) do
    case PtzTarget.controllable(target) do
      :ok ->
        {:noreply, %{state | target: %{state.target | device_group_ids: target.device_group_ids}}}

      {:error, reason} ->
        stop(state, reason)
    end
  end

  # An unreadable camera is checked again; the agent and the permission check
  # still apply meanwhile.
  defp rechecked({:error, _reason}, state), do: {:noreply, state}

  # Operator requests

  defp as_controller(state, fun), do: state |> authorized(fun) |> reply()

  defp authorized(state, fun) do
    case PtzTarget.authorize(state.actor, state.target) do
      :ok ->
        fun.(state)

      {:error, reason} ->
        Audit.refused(state.target.camera_source_id, state.actor.id, reason, state.opts)
        {:error, reason, state}
    end
  end

  defp reply({:ok, state}), do: {:reply, :ok, state}
  defp reply({:refused, reason, state}), do: {:reply, {:error, reason}, state}

  defp reply({:error, reason, state}),
    do: {:stop, :normal, {:error, reason}, close(state, reason)}

  # Sends the latest waiting move, or arms a timer when one was just sent.
  defp send_pending(%{opened: nil} = state), do: {:ok, state}

  defp send_pending(%{pending: move} = state) do
    case state.next_move_at - now() do
      wait when wait > 0 ->
        {:ok, arm_move_timer(state, wait)}

      _due ->
        with {:ok, state} <- send_frame(state, {:move, move}) do
          {:ok,
           track(
             %{state | pending: nil, next_move_at: now() + state.timing.move_interval_ms},
             move
           )}
        end
    end
  end

  defp arm_move_timer(%{move_timer: nil} = state, wait),
    do: %{state | move_timer: Process.send_after(self(), :send_pending, wait)}

  defp arm_move_timer(state, _wait), do: state

  defp track(
         %{movement: %Movement{hold_id: hold_id} = movement} = state,
         %{hold_id: hold_id} = move
       ),
       do: %{state | movement: Movement.track(movement, move, state.seq)}

  defp track(state, move),
    do: %{finish_movement(state, :superseded) | movement: Movement.start(move, state.seq)}

  defp goto_preset(%{opened: nil} = state, _preset_id), do: {:refused, :not_ready, state}

  defp goto_preset(state, preset_id) do
    preset = Enum.find(state.opened.presets, &(&1.id == preset_id))

    cond do
      is_nil(preset) and preset_id != "home" -> {:refused, :preset_not_found, state}
      now() < state.next_preset_at -> {:refused, :rate_limited, state}
      true -> send_preset(state, preset_id, preset && preset.name)
    end
  end

  defp send_preset(state, preset_id, name) do
    state = %{
      touch(state)
      | pending: nil,
        next_preset_at: now() + state.timing.preset_interval_ms
    }

    with {:ok, state} <- send_frame(state, {:preset, preset_id}) do
      preset = row(state, %{event_kind: :preset, preset_id: preset_id, preset_name: name})
      Audit.write_later([preset], state.opts)
      {:ok, finish_movement(state, :superseded)}
    end
  end

  defp finish_after({:ok, state}, reason), do: {:ok, finish_movement(state, reason)}
  defp finish_after(error, _reason), do: error

  defp finish_movement(%{movement: nil} = state, _reason), do: state

  defp finish_movement(state, reason) do
    Audit.write_later(movement_rows(state, reason), state.opts)
    %{state | movement: nil}
  end

  # Ending the session

  defp stop(state, reason), do: {:stop, :normal, close(state, reason)}

  # The name is given up before anyone is told, so that whoever is told can take
  # control at once.
  defp close(state, reason) do
    if reason not in @agent_gone, do: send_frame(state, :close)

    Audit.write_later(
      movement_rows(state, reason) ++ [released_row(state, reason)],
      state.opts
    )

    free_name(state)
    PtzPubSub.broadcast_control(state.target.camera_source_id, nil)
    notify(state, {:closed, reason})
    state
  end

  # The registry drops a dead process's name a moment later, so an immediate
  # retry would find the camera in use.
  defp free_name(state) do
    :global.unregister_name(global_name(state.target.camera_source_id))
    state
  end

  defp movement_rows(%{movement: nil}, _reason), do: []

  defp movement_rows(%{movement: movement} = state, reason),
    do: [row(state, Movement.finish(movement, reason))]

  defp released_row(state, reason),
    do: row(state, %{event_kind: :control_released, reason: Atom.to_string(reason)})

  defp row(state, fields) do
    Map.merge(fields, %{
      camera_source_id: state.target.camera_source_id,
      session_id: state.session_id,
      actor_id: state.actor.id
    })
  end

  defp send_frame(state, action) do
    state = %{state | seq: state.seq + 1}
    request = Protocol.request(state.session_id, state.seq, action)

    case AgentCommandBus.send_camera_ptz_request(state.control_pid, request) do
      :ok -> {:ok, state}
      {:error, :agent_upgrade_required} -> {:error, :agent_upgrade_required, state}
      {:error, _reason} -> {:error, :agent_offline, state}
    end
  end

  defp notify(state, event),
    do: send(state.owner, {:camera_ptz, state.target.camera_source_id, event})

  defp touch(state) do
    if state.idle_timer, do: :erlang.cancel_timer(state.idle_timer)
    %{state | idle_timer: :erlang.start_timer(state.timing.idle_ms, self(), :idle)}
  end

  defp schedule_recheck(state) do
    Process.send_after(self(), :recheck, state.timing.recheck_ms)
    %{state | recheck_ref: nil}
  end

  defp now, do: System.monotonic_time(:millisecond)
end
