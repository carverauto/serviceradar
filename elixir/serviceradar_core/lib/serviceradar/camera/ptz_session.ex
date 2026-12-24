defmodule ServiceRadar.Camera.PtzSession do
  @moduledoc """
  Moving a camera (OpenSpec `add-camera-ptz-control`, designs D2, D5 and D7-D10).

  A session is one operator's control of one camera, at most one per camera in
  the cluster. It lives on the node that opened it, ends when its owner exits,
  and releases control after 15 seconds without a move, hold or preset. Frames go
  to the camera's agent over its control stream and are never stored; the agent
  stops the camera by itself when confirmations stop.

  ## For a LiveView

      :ok = PtzSession.subscribe(camera_source_id)
      PtzSession.controller(camera_source_id)
      PtzSession.prepare(socket.assigns.current_scope, camera_source_id)

      {:ok, session} = PtzSession.open(socket.assigns.current_scope, camera_source_id)
      :ok = PtzSession.move(session, %{hold_id: hold_id, pan: -40, tilt: 0, zoom: 0})
      :ok = PtzSession.hold(session, hold_id)
      :ok = PtzSession.stop(session)
      :ok = PtzSession.preset(session, "home")
      :ok = PtzSession.release(session)

  `open/3` takes control, so call it when the operator first uses the controls,
  not when the page loads. A move may follow at once: it waits for the agent.
  Send `hold/2` every 250 ms while the control is pressed, from the browser's
  timer rather than the server's, so that a frozen tab also stops the camera.

  `prepare/3` is for when the page loads. The agent reads what `open/3` needs from
  the camera and keeps it for three minutes, so that a page that repeats the call
  every 15 seconds has control at once. It takes no control and moves nothing. The
  caller receives `{:camera_ptz_prepared, camera_source_id, %{presets: presets,
  capabilities: capabilities}}`, or nothing when the camera did not answer or its
  agent is too old; opening it then works as without the call.

  The process that called `open/3` owns the session and receives
  `{:camera_ptz, camera_source_id, event}`:

    * `{:opened, %{presets: [%{id: id, name: name}], capabilities: capabilities}}`
    * `{:stopped, %{reason: reason, confirmed: confirmed}}` - the camera stopped.
      `confirmed: false` means it has not accepted the stop yet and may still be
      moving; the agent retries, and reports again once it is accepted.
    * `{:failed, failure_class}` - the camera refused a move or preset
    * `{:closed, reason}` - always the last event; `reason` is `:released`,
      `:idle`, or the refusal or failure class that ended the session

  Subscribers to `subscribe/1` receive
  `{:camera_ptz_control, camera_source_id, controller | nil}` whenever control is
  taken or freed. A controller names a user, so show it only to viewers who may
  move the camera.

  ## Refusals

  `open/3` returns `{:error, reason}`: `:not_found` (also for a camera the caller
  may not view), `:forbidden`, `:camera_retired`, `:camera_missing`,
  `:ptz_unsupported`, `:assignment_not_found`, `:agent_offline`,
  `:agent_upgrade_required`, `{:in_use, controller | nil}`, or `:unavailable`
  when the camera could not be read or the audit row could not be written.

  `move/2`, `hold/2` and `preset/2` return `{:error, :session_closed}` once the
  session is gone, and `{:error, :forbidden}` when the operator lost permission,
  which also stops the camera and closes the session. `move/2` can also return
  `:invalid_move`, and `preset/2` can also return `:not_ready` (before
  `opened`), `:preset_not_found` and `:rate_limited`. `stop/1` is never refused
  for permission loss or rate-limited, and `release/1` always returns `:ok`.
  """

  alias Ash.Scope.ToOpts
  alias ServiceRadar.Camera.PtzPubSub
  alias ServiceRadar.Camera.PtzSession.Audit
  alias ServiceRadar.Camera.PtzSession.Preparation
  alias ServiceRadar.Camera.PtzSession.Server
  alias ServiceRadar.Camera.PtzTarget
  alias ServiceRadar.Edge.AgentCommandBus

  # Longer than one write to the agent's control stream may take.
  @call_timeout 10_000

  @type session :: pid()
  @type controller :: %{user_id: String.t(), name: String.t()}
  @type move :: %{
          hold_id: String.t(),
          pan: -100..100,
          tilt: -100..100,
          zoom: -100..100
        }

  @doc """
  Takes control of a camera for the calling process.

  `scope` is anything `Ash.Scope.ToOpts` reads an actor from. Options are for
  tests: the functions `:load_target`, `:record_audit` and
  `:find_control_session` stand in for the database and the agent lookup, and
  `:timing` changes the server's intervals.
  """
  @spec open(term(), String.t(), keyword()) :: {:ok, session()} | {:error, term()}
  def open(scope, camera_source_id, opts \\ []) when is_binary(camera_source_id) do
    load_target = Keyword.get(opts, :load_target, &PtzTarget.load/1)

    with {:ok, %{id: _} = actor} <- ToOpts.get_actor(scope),
         {:ok, target} <- load_target.(camera_source_id) do
      case start(actor, controller(scope, actor), target, opts) do
        {:ok, session} ->
          {:ok, session}

        {:error, reason} ->
          Audit.refused(target.camera_source_id, actor.id, reason, opts)
          {:error, visible_reason(actor, target, reason)}
      end
    else
      {:error, _reason} = error -> error
      _no_user -> {:error, :forbidden}
    end
  end

  @doc """
  Prepares a camera that the caller may move, so that control opens at once.

  Refusals are those of `open/3`, but none is audited, and a page need not show
  them. Tests may replace `:load_target` and `:find_prepare_session`.
  """
  @spec prepare(term(), String.t(), keyword()) :: :ok | {:error, term()}
  def prepare(scope, camera_source_id, opts \\ []) when is_binary(camera_source_id) do
    load_target = Keyword.get(opts, :load_target, &PtzTarget.load/1)
    find = Keyword.get(opts, :find_prepare_session, &AgentCommandBus.camera_ptz_prepare_session/1)

    with {:ok, %{id: _} = actor} <- ToOpts.get_actor(scope),
         {:ok, target} <- load_target.(camera_source_id),
         {:actor, _actor, _target, :ok} <-
           {:actor, actor, target, PtzTarget.authorize(actor, target)},
         :ok <- PtzTarget.controllable(target),
         {:ok, control_pid} <- find.(target.agent_id) do
      Preparation.start(self(), target, control_pid)
    else
      {:actor, actor, target, {:error, reason}} -> {:error, visible_reason(actor, target, reason)}
      {:error, _reason} = error -> error
      _no_user -> {:error, :forbidden}
    end
  end

  @doc "Starts or changes a movement. Speeds are -100..100; positive is right, up and in."
  @spec move(session(), move()) :: :ok | {:error, term()}
  def move(session, %{hold_id: hold_id, pan: pan, tilt: tilt, zoom: zoom})
      when is_binary(hold_id) and hold_id != "" and pan in -100..100 and tilt in -100..100 and
             zoom in -100..100,
      do: call(session, {:move, %{hold_id: hold_id, pan: pan, tilt: tilt, zoom: zoom}})

  def move(_session, _move), do: {:error, :invalid_move}

  @doc "Confirms that the control `hold_id` is still pressed. Never starts a movement."
  @spec hold(session(), String.t()) :: :ok | {:error, term()}
  def hold(session, hold_id) when is_binary(hold_id), do: call(session, {:hold, hold_id})

  @doc "Stops the camera and keeps control."
  @spec stop(session()) :: :ok | {:error, term()}
  def stop(session), do: call(session, :stop)

  @doc "Sends the camera to `\"home\"` or to a preset from the `opened` event."
  @spec preset(session(), String.t()) :: :ok | {:error, term()}
  def preset(session, preset_id) when is_binary(preset_id),
    do: call(session, {:preset, preset_id})

  @doc "Stops the camera and gives up control."
  @spec release(session()) :: :ok
  def release(session) do
    _ = call(session, :release)
    :ok
  end

  @doc "Who controls the camera now, or `nil`."
  @spec controller(String.t()) :: controller() | nil
  def controller(camera_source_id) when is_binary(camera_source_id) do
    with pid when is_pid(pid) <- Server.whereis(camera_source_id),
         %{} = controller <- call(pid, :controller) do
      controller
    else
      _free -> nil
    end
  end

  @doc "Subscribes the caller to who controls the camera."
  @spec subscribe(String.t()) :: :ok | {:error, term()}
  def subscribe(camera_source_id), do: PtzPubSub.subscribe_control(camera_source_id)

  defp start(actor, controller, target, opts) do
    find = Keyword.get(opts, :find_control_session, &AgentCommandBus.camera_ptz_control_session/1)

    with :ok <- PtzTarget.authorize(actor, target),
         :ok <- PtzTarget.controllable(target),
         {:ok, control_pid} <- find.(target.agent_id),
         {:ok, session} <-
           start_server(%{
             owner: self(),
             actor: actor,
             controller: controller,
             target: target,
             control_pid: control_pid,
             opts: opts
           }) do
      case call(session, :take_control) do
        :ok -> {:ok, session}
        {:error, _reason} = error -> error
      end
    end
  end

  defp start_server(args) do
    case DynamicSupervisor.start_child(Server.supervisor(), {Server, args}) do
      {:ok, _session} = started ->
        started

      {:error, {:already_started, _pid}} ->
        {:error, {:in_use, controller(args.target.camera_source_id)}}

      {:error, _reason} ->
        {:error, :unavailable}
    end
  end

  # Whether a camera exists is not told to someone who may not view it.
  defp visible_reason(actor, target, :forbidden),
    do: if(PtzTarget.viewable?(actor, target), do: :forbidden, else: :not_found)

  defp visible_reason(_actor, _target, reason), do: reason

  defp controller(scope, actor) do
    user = Map.get(scope, :user) || actor
    name = Map.get(user, :display_name) || Map.get(user, :email) || actor.id
    %{user_id: actor.id, name: to_string(name)}
  end

  defp call(session, request) do
    GenServer.call(session, request, @call_timeout)
  catch
    :exit, _reason -> {:error, :session_closed}
  end
end
