defmodule ServiceRadarWebNG.CameraPtz.MobileSession do
  @moduledoc """
  Long-lived owner process for mobile PTZ control sessions.

  `ServiceRadar.Camera.PtzSession.open/3` monitors the calling process and closes
  camera control the instant it exits. Because Phoenix HTTP requests are
  stateless and short-lived, this GenServer owns the `PtzSession` across
  consecutive mobile `move`/`hold`/`stop`/`preset`/`release` calls while
  preserving `PtzSession.Server`'s idle timeout, permission rechecks, throttles,
  agent dead-man stop, and audit trail.

  Sessions are registered globally under `{__MODULE__, camera_source_id}` so
  multi-replica `web-ng` pods route calls for the same camera to the single
  session owner. Access is strictly pinned to the originating
  `{owner_user_id, owner_grant_id}` pair so neither another operator nor another
  OAuth grant for the same operator can hijack, stop, or release an active
  session.
  """

  use GenServer, restart: :temporary

  alias Ash.Scope.ToOpts
  alias ServiceRadar.Camera.PtzSession

  @call_timeout 10_000
  @default_supervisor ServiceRadarWebNG.CameraPtz.Supervisor

  @closing_reasons [
    :session_closed,
    :forbidden,
    :camera_retired,
    :camera_missing,
    :agent_offline,
    :superseded,
    :session_unknown
  ]

  @type snapshot :: %{
          presets: [map()] | nil,
          capabilities: map() | nil,
          controller: map(),
          owned_by_caller?: boolean()
        }

  @spec whereis(String.t()) :: pid() | nil
  def whereis(camera_source_id) when is_binary(camera_source_id) do
    case :global.whereis_name(global_name(camera_source_id)) do
      pid when is_pid(pid) -> pid
      :undefined -> nil
    end
  end

  @spec snapshot(String.t(), String.t(), String.t() | nil) :: {:ok, snapshot()} | :none
  def snapshot(camera_source_id, actor_id, grant_id) when is_binary(camera_source_id) do
    case whereis(camera_source_id) do
      nil ->
        :none

      pid ->
        case call(pid, {:snapshot, actor_id, grant_id}) do
          {:ok, _snapshot} = ok -> ok
          {:error, :session_closed} -> :none
        end
    end
  end

  @spec move(term(), String.t(), String.t() | nil, map(), keyword()) :: :ok | {:error, term()}
  def move(scope, camera_source_id, grant_id, move_map, opts \\ [])
      when is_binary(camera_source_id) and is_map(move_map) do
    with {:ok, %{id: actor_id} = actor} <- actor_from_scope(scope),
         {:ok, pid} <- ensure_started(scope, actor, camera_source_id, grant_id, opts) do
      call(pid, {:move, actor_id, grant_id, move_map})
    end
  end

  @spec hold(String.t(), String.t(), String.t() | nil, String.t(), keyword()) :: :ok | {:error, term()}
  def hold(camera_source_id, actor_id, grant_id, hold_id, _opts \\ [])
      when is_binary(camera_source_id) and is_binary(hold_id) do
    case whereis(camera_source_id) do
      nil -> {:error, :session_closed}
      pid -> call(pid, {:hold, actor_id, grant_id, hold_id})
    end
  end

  @spec stop(String.t(), String.t(), String.t() | nil, keyword()) :: :ok | {:error, term()}
  def stop(camera_source_id, actor_id, grant_id, _opts \\ []) when is_binary(camera_source_id) do
    case whereis(camera_source_id) do
      nil ->
        :ok

      pid ->
        case call(pid, {:stop, actor_id, grant_id}) do
          {:error, :session_closed} -> :ok
          other -> other
        end
    end
  end

  @spec preset(term(), String.t(), String.t() | nil, String.t(), keyword()) :: :ok | {:error, term()}
  def preset(scope, camera_source_id, grant_id, preset_id, opts \\ [])
      when is_binary(camera_source_id) and is_binary(preset_id) do
    with {:ok, %{id: actor_id} = actor} <- actor_from_scope(scope),
         {:ok, pid} <- ensure_started(scope, actor, camera_source_id, grant_id, opts) do
      call(pid, {:preset, actor_id, grant_id, preset_id})
    end
  end

  @spec release(String.t(), String.t(), String.t() | nil, keyword()) :: :ok | {:error, term()}
  def release(camera_source_id, actor_id, grant_id, _opts \\ []) when is_binary(camera_source_id) do
    case whereis(camera_source_id) do
      nil ->
        :ok

      pid ->
        case call(pid, {:release, actor_id, grant_id}) do
          {:error, :session_closed} -> :ok
          other -> other
        end
    end
  end

  def start_link(args) do
    GenServer.start_link(__MODULE__, args, name: {:global, global_name(args.camera_source_id)})
  end

  @impl true
  def init(args) do
    {:ok,
     %{
       camera_source_id: args.camera_source_id,
       scope: args.scope,
       actor: args.actor,
       owner_user_id: args.actor.id,
       owner_grant_id: args.grant_id,
       controller: fallback_controller(args.scope, args.actor),
       ptz_session_mod: args.ptz_session_mod,
       session_opts: args.session_opts,
       ptz_pid: nil,
       ptz_ref: nil,
       presets: nil,
       capabilities: nil,
       ready?: false,
       waiting_preset: nil
     }}
  end

  @impl true
  def handle_call(:open, _from, %{ptz_pid: nil} = state) do
    case state.ptz_session_mod.open(state.scope, state.camera_source_id, state.session_opts) do
      {:ok, ptz_pid} ->
        ptz_ref = Process.monitor(ptz_pid)
        controller = state.ptz_session_mod.controller(state.camera_source_id) || state.controller
        {:reply, :ok, %{state | ptz_pid: ptz_pid, ptz_ref: ptz_ref, controller: controller}}

      {:error, reason} ->
        {:stop, :normal, {:error, reason}, free_name(state)}
    end
  end

  def handle_call(:open, _from, state), do: {:reply, :ok, state}

  def handle_call({:snapshot, actor_id, grant_id}, _from, state) do
    snap = %{
      presets: state.presets,
      capabilities: state.capabilities,
      controller: state.controller,
      owned_by_caller?: same_owner?(state, actor_id, grant_id)
    }

    {:reply, {:ok, snap}, state}
  end

  def handle_call({:move, actor_id, grant_id, move_map}, _from, state) do
    with_owner(state, actor_id, grant_id, fn ->
      if is_nil(state.ptz_pid) do
        {:reply, {:error, :not_ready}, state}
      else
        state = cancel_waiting_preset(state)
        handle_ptz_reply(state.ptz_session_mod.move(state.ptz_pid, move_map), state)
      end
    end)
  end

  def handle_call({:hold, actor_id, grant_id, hold_id}, _from, state) do
    with_owner(state, actor_id, grant_id, fn ->
      if is_nil(state.ptz_pid) do
        {:reply, {:error, :session_closed}, state}
      else
        handle_ptz_reply(state.ptz_session_mod.hold(state.ptz_pid, hold_id), state)
      end
    end)
  end

  def handle_call({:stop, actor_id, grant_id}, _from, state) do
    with_owner(state, actor_id, grant_id, fn ->
      state = cancel_waiting_preset(state)

      if is_nil(state.ptz_pid) do
        {:reply, :ok, state}
      else
        handle_ptz_reply(state.ptz_session_mod.stop(state.ptz_pid), state)
      end
    end)
  end

  def handle_call({:preset, actor_id, grant_id, preset_id}, from, state) do
    with_owner(state, actor_id, grant_id, fn ->
      cond do
        is_nil(state.ptz_pid) ->
          {:reply, {:error, :not_ready}, state}

        not state.ready? ->
          {:noreply, %{cancel_waiting_preset(state) | waiting_preset: {preset_id, from}}}

        true ->
          state = cancel_waiting_preset(state)
          handle_ptz_reply(state.ptz_session_mod.preset(state.ptz_pid, preset_id), state)
      end
    end)
  end

  def handle_call({:release, actor_id, grant_id}, _from, state) do
    with_owner(state, actor_id, grant_id, fn ->
      state = state |> reply_waiting_preset({:error, :session_closed}) |> release_ptz()
      {:stop, :normal, :ok, free_name(state)}
    end)
  end

  @impl true
  def handle_info({:camera_ptz, id, {:opened, opened}}, %{camera_source_id: id} = state) do
    waiting = state.waiting_preset

    state = %{
      state
      | presets: Map.get(opened, :presets),
        capabilities: Map.get(opened, :capabilities) || state.capabilities,
        ready?: true,
        waiting_preset: nil
    }

    dispatch_waiting_preset(state, waiting)
  end

  def handle_info({:camera_ptz, id, {:closed, _reason}}, %{camera_source_id: id} = state) do
    state = reply_waiting_preset(state, {:error, :session_closed})
    {:stop, :normal, state |> demonitor_ptz() |> free_name()}
  end

  def handle_info({:DOWN, ref, :process, pid, _reason}, %{ptz_ref: ref, ptz_pid: pid} = state) do
    state = reply_waiting_preset(state, {:error, :session_closed})
    {:stop, :normal, free_name(%{state | ptz_pid: nil, ptz_ref: nil})}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp ensure_started(scope, actor, camera_source_id, grant_id, opts) do
    case whereis(camera_source_id) do
      pid when is_pid(pid) -> {:ok, pid}
      nil -> start_and_open(scope, actor, camera_source_id, grant_id, opts)
    end
  end

  defp start_and_open(scope, actor, camera_source_id, grant_id, opts) do
    supervisor = Keyword.get(opts, :supervisor, @default_supervisor)

    args = %{
      camera_source_id: camera_source_id,
      scope: scope,
      actor: actor,
      grant_id: grant_id,
      ptz_session_mod: Keyword.get(opts, :ptz_session, PtzSession),
      session_opts: Keyword.get(opts, :session_opts, [])
    }

    case DynamicSupervisor.start_child(supervisor, {__MODULE__, args}) do
      {:ok, pid} ->
        case call(pid, :open) do
          :ok -> {:ok, pid}
          {:error, _reason} = error -> error
        end

      {:error, {:already_started, pid}} ->
        {:ok, pid}

      {:error, _reason} ->
        {:error, :unavailable}
    end
  end

  defp with_owner(state, actor_id, grant_id, fun) do
    if same_owner?(state, actor_id, grant_id) do
      fun.()
    else
      {:reply, {:error, {:in_use, state.controller}}, state}
    end
  end

  defp same_owner?(state, actor_id, grant_id) do
    state.owner_user_id == actor_id and state.owner_grant_id == grant_id
  end

  defp handle_ptz_reply(:ok, state), do: {:reply, :ok, state}

  defp handle_ptz_reply({:error, reason}, state) when reason in @closing_reasons do
    {:stop, :normal, {:error, reason}, state |> demonitor_ptz() |> free_name()}
  end

  defp handle_ptz_reply({:error, reason}, state), do: {:reply, {:error, reason}, state}

  defp dispatch_waiting_preset(%{ptz_pid: pid} = state, {preset_id, from}) when is_pid(pid) do
    case handle_ptz_reply(state.ptz_session_mod.preset(pid, preset_id), state) do
      {:reply, result, state} ->
        GenServer.reply(from, result)
        {:noreply, state}

      {:stop, reason, result, state} ->
        GenServer.reply(from, result)
        {:stop, reason, state}
    end
  end

  defp dispatch_waiting_preset(state, _waiting), do: {:noreply, state}

  defp cancel_waiting_preset(state), do: reply_waiting_preset(state, {:error, :not_ready})

  defp reply_waiting_preset(%{waiting_preset: {_preset_id, from}} = state, result) do
    GenServer.reply(from, result)
    %{state | waiting_preset: nil}
  end

  defp reply_waiting_preset(state, _result), do: state

  defp release_ptz(%{ptz_pid: pid} = state) when is_pid(pid) do
    state = demonitor_ptz(%{state | ptz_pid: nil})
    _ = state.ptz_session_mod.release(pid)
    state
  end

  defp release_ptz(state), do: state

  defp demonitor_ptz(%{ptz_ref: ref} = state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    %{state | ptz_ref: nil}
  end

  defp demonitor_ptz(state), do: state

  # Unregister eagerly so an immediate reopen does not collide with a stopping process.
  defp free_name(state) do
    :global.unregister_name(global_name(state.camera_source_id))
    state
  end

  defp actor_from_scope(scope) do
    case ToOpts.get_actor(scope) do
      {:ok, %{id: _id} = actor} -> {:ok, actor}
      _other -> {:error, :forbidden}
    end
  end

  defp fallback_controller(scope, actor) do
    user = Map.get(scope, :user) || actor
    name = Map.get(user, :display_name) || Map.get(user, :email) || actor.id
    %{user_id: actor.id, name: to_string(name)}
  end

  defp global_name(camera_source_id), do: {__MODULE__, camera_source_id}

  defp call(pid, message) do
    GenServer.call(pid, message, @call_timeout)
  catch
    :exit, _reason -> {:error, :session_closed}
  end
end
