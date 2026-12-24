defmodule ServiceRadarWebNGWeb.CameraLive.PtzControl do
  @moduledoc """
  Moving the camera a live page shows (OpenSpec `add-camera-ptz-control`, design
  D11): the page's side of `ServiceRadar.Camera.PtzSession`.

  The LiveView owns the session and keeps its state in the `:ptz` assign, which is
  `nil` when the page offers no controls: outside live mode, and for a camera that
  cannot move. A viewer who may not move it sees them disabled. The page calls `sync/1` after
  anything that can change that, and passes on the pad's `ptz_*` events and the
  session's messages.

  Opening a session takes control of the camera, so it happens on the first press
  and not when the page loads. Every `sync/1` instead has the camera prepared, so
  that its presets are listed and the first press need not wait for the camera.
  """

  import Phoenix.Component, only: [assign: 3]

  alias Phoenix.LiveView.Socket
  alias ServiceRadar.Camera.PtzCapabilities
  alias ServiceRadar.Camera.PtzSession
  alias ServiceRadar.Camera.PtzTarget
  alias ServiceRadar.Edge.AgentCommandBus
  alias ServiceRadarWebNGWeb.CameraAccess

  # Reasons that a press cannot change, so the pad is disabled until a later
  # `sync/1` finds the camera usable again.
  @unavailable [
    :forbidden,
    :not_found,
    :camera_retired,
    :camera_missing,
    :ptz_unsupported,
    :assignment_not_found,
    :agent_offline,
    :agent_upgrade_required
  ]

  # `presets` is `nil` until the camera has named them. `ready?` says that the
  # session has opened, and `waiting_preset` is sent when it does.
  @type t :: %{
          camera_source_id: String.t(),
          user_id: String.t(),
          capabilities: map(),
          unavailable: atom() | nil,
          controller: map() | nil,
          session: pid() | nil,
          ready?: boolean(),
          presets: [map()] | nil,
          hold_id: String.t() | nil,
          moving?: boolean(),
          waiting_preset: String.t() | nil,
          may_be_moving?: boolean(),
          notice: atom() | nil
        }

  @doc "The assigns a page needs before its first render."
  @spec assigns() :: keyword()
  def assigns, do: [ptz: nil, ptz_subscriptions: MapSet.new()]

  @doc "Whether the operator is pressing a control."
  @spec moving?(Socket.t()) :: boolean()
  def moving?(%{assigns: %{ptz: %{moving?: moving?}}}), do: moving?
  def moving?(_socket), do: false

  @doc """
  Matches the controls to what the page shows now, releasing a camera it no
  longer shows. Needs a connected socket, because it reads the viewer's access.
  """
  @spec sync(Socket.t()) :: Socket.t()
  def sync(socket) do
    source = movable_source(socket)

    cond do
      is_nil(source) -> leave(socket)
      shown_camera(socket) != source.id -> socket |> leave() |> if_allowed(source, &enter/2)
      # The session checks every confirmation, which a read here would only delay.
      moving?(socket) -> socket
      true -> if_allowed(socket, source, &refresh/2)
    end
  end

  @doc "Gives up control and removes the controls."
  @spec leave(Socket.t()) :: Socket.t()
  def leave(%{assigns: %{ptz: %{session: session, camera_source_id: id}}} = socket) do
    if session do
      deps(socket).session.release(session)
      drop_session_events(id)
    end

    assign(socket, :ptz, nil)
  end

  def leave(socket), do: assign(socket, :ptz, nil)

  @doc "Handles an event of the pad. Every value in it comes from the browser."
  @spec handle_event(String.t(), map(), Socket.t()) :: Socket.t()
  def handle_event(_event, _params, %{assigns: %{ptz: nil}} = socket), do: socket
  def handle_event(_event, _params, %{assigns: %{ptz: %{unavailable: :forbidden}}} = socket), do: socket

  def handle_event("ptz_move", params, %{assigns: %{ptz: ptz}} = socket) do
    case parse_move(params, ptz.capabilities) do
      {:ok, move} -> move(socket, move)
      :error -> socket
    end
  end

  def handle_event(
        "ptz_hold",
        %{"hold_id" => hold_id},
        %{assigns: %{ptz: %{session: session, hold_id: hold_id}}} = socket
      )
      when is_pid(session), do: request(socket, &deps(socket).session.hold(&1, hold_id))

  def handle_event("ptz_stop", _params, socket),
    do: socket |> update_ptz(%{moving?: false, waiting_preset: nil}) |> request(&deps(socket).session.stop(&1))

  def handle_event("ptz_take", _params, socket), do: take_control(socket)

  def handle_event("ptz_release", _params, %{assigns: %{ptz: %{session: session}}} = socket) when is_pid(session) do
    deps(socket).session.release(session)
    drop_session_events(socket.assigns.ptz.camera_source_id)
    update_ptz(socket, Map.put(ended(), :controller, nil))
  end

  def handle_event("ptz_preset", %{"id" => id}, socket) when is_binary(id) and byte_size(id) in 1..256,
    do: socket |> take_control() |> preset(id)

  def handle_event(_event, _params, socket), do: socket

  @doc "Handles a message of the session, or of who controls the camera."
  @spec handle_info(tuple(), Socket.t()) :: Socket.t()
  def handle_info({:camera_ptz_control, id, controller}, %{assigns: %{ptz: %{camera_source_id: id}}} = socket),
    do: update_ptz(socket, %{controller: controller})

  def handle_info({:camera_ptz, id, event}, %{assigns: %{ptz: %{camera_source_id: id, session: session}}} = socket)
      when is_pid(session), do: session_event(event, socket)

  def handle_info(
        {:camera_ptz_prepared, id, prepared},
        %{assigns: %{ptz: %{camera_source_id: id, unavailable: nil}}} = socket
      ), do: answered(socket, prepared)

  # A session or camera this page already left.
  def handle_info(_message, socket), do: socket

  defp movable_source(%{assigns: %{live_mode?: true, source: %{id: id} = source, camera_source_id: id}}),
    do: if(PtzCapabilities.ptz?(source), do: source)

  defp movable_source(_socket), do: nil

  defp shown_camera(%{assigns: %{ptz: %{camera_source_id: id}}}), do: id
  defp shown_camera(_socket), do: nil

  defp if_allowed(socket, source, show) do
    case deps(socket).can_move?.(socket.assigns.current_scope, source.id) do
      {:ok, true} -> show.(socket, source)
      {:ok, false} -> socket |> leave() |> assign(:ptz, controls(socket, source, :forbidden, nil))
      # What the page shows stays until the next check.
      {:error, _reason} -> socket
    end
  end

  defp enter(socket, source) do
    socket = subscribe(socket, source.id)

    controller = deps(socket).session.controller(source.id)
    socket |> assign(:ptz, controls(socket, source, unavailable(socket, source), controller)) |> prepare()
  end

  defp controls(socket, source, unavailable, controller) do
    Map.merge(ended(), %{
      camera_source_id: source.id,
      user_id: socket.assigns.current_scope.user.id,
      capabilities: source.ptz_capabilities,
      unavailable: unavailable,
      controller: controller,
      presets: nil,
      hold_id: nil,
      may_be_moving?: false,
      notice: nil
    })
  end

  defp refresh(%{assigns: %{ptz: %{session: session}}} = socket, _source) when is_pid(session), do: prepare(socket)

  defp refresh(socket, source) do
    socket
    |> subscribe(source.id)
    |> update_ptz(%{
      capabilities: source.ptz_capabilities,
      unavailable: unavailable(socket, source),
      controller: deps(socket).session.controller(source.id)
    })
    |> prepare()
  end

  # A refusal is not shown: control then opens as it would without this.
  defp prepare(%{assigns: %{ptz: %{unavailable: nil, camera_source_id: id}}} = socket) do
    deps(socket).session.prepare(socket.assigns.current_scope, id)
    socket
  end

  defp prepare(socket), do: socket

  defp subscribe(socket, id) do
    if MapSet.member?(socket.assigns.ptz_subscriptions, id) do
      socket
    else
      deps(socket).session.subscribe(id)
      assign(socket, :ptz_subscriptions, MapSet.put(socket.assigns.ptz_subscriptions, id))
    end
  end

  defp unavailable(socket, source) do
    target = %PtzTarget{
      camera_source_id: source.id,
      agent_id: source.assigned_agent_id,
      plugin_assignment_id: source.discovery_assignment_id,
      ptz_capabilities: source.ptz_capabilities,
      retired_at: source.retired_at,
      missing_since: source.missing_since
    }

    with :ok <- PtzTarget.controllable(target),
         {:ok, _control} <- deps(socket).find_agent.(target.agent_id) do
      nil
    else
      {:error, reason} -> reason
    end
  end

  # A session that ended during a press needs a new press, not the rest of that one.
  defp move(%{assigns: %{ptz: %{session: nil, hold_id: hold_id}}} = socket, %{hold_id: hold_id}), do: socket

  defp move(socket, move) do
    socket
    |> take_control()
    |> update_ptz(%{hold_id: move.hold_id, waiting_preset: nil})
    |> request(&deps(socket).session.move(&1, move), %{moving?: true, may_be_moving?: false, notice: nil})
  end

  defp preset(%{assigns: %{ptz: %{session: nil}}} = socket, _id), do: socket

  # Presets can be sent only once the session has opened.
  defp preset(%{assigns: %{ptz: %{ready?: false}}} = socket, id), do: update_ptz(socket, %{waiting_preset: id})

  defp preset(socket, id), do: request(socket, &deps(socket).session.preset(&1, id), %{notice: nil})

  defp take_control(%{assigns: %{ptz: %{session: session}}} = socket) when is_pid(session), do: socket

  defp take_control(%{assigns: %{ptz: ptz}} = socket) do
    case deps(socket).session.open(socket.assigns.current_scope, ptz.camera_source_id) do
      {:ok, session} ->
        update_ptz(socket, %{session: session, unavailable: nil, notice: nil})

      {:error, {:in_use, controller}} ->
        update_ptz(socket, %{controller: controller || %{user_id: nil, name: nil}})

      {:error, reason} ->
        refused(socket, reason)
    end
  end

  defp request(socket, fun, on_success \\ %{})
  defp request(%{assigns: %{ptz: %{session: nil}}} = socket, _fun, _on_success), do: socket

  defp request(%{assigns: %{ptz: %{session: session}}} = socket, fun, on_success) do
    case fun.(session) do
      :ok ->
        update_ptz(socket, on_success)

      {:error, reason} when reason in [:not_ready, :preset_not_found, :rate_limited] ->
        refused(socket, reason)

      {:error, reason} ->
        drop_session_events(socket.assigns.ptz.camera_source_id)
        socket |> update_ptz(ended()) |> refused(reason)
    end
  end

  # A session sends its last event before it answers, so none arrives later.
  defp drop_session_events(id) do
    receive do
      {:camera_ptz, ^id, _event} -> drop_session_events(id)
    after
      0 -> :ok
    end
  end

  defp refused(socket, reason) when reason in @unavailable, do: update_ptz(socket, %{unavailable: reason})
  defp refused(socket, :released), do: socket
  defp refused(socket, reason), do: update_ptz(socket, %{notice: reason})

  defp session_event({:opened, opened}, socket) do
    waiting = socket.assigns.ptz.waiting_preset
    socket = socket |> answered(opened) |> update_ptz(%{ready?: true, waiting_preset: nil})

    if waiting, do: preset(socket, waiting), else: socket
  end

  # This can answer an earlier press, so it does not end the current one.
  defp session_event({:stopped, stopped}, socket) do
    socket = update_ptz(socket, %{may_be_moving?: not stopped.confirmed})
    if stopped.reason == :dead_man, do: refused(socket, :dead_man), else: socket
  end

  defp session_event({:failed, failure_class}, socket), do: update_ptz(socket, %{notice: failure_class})
  defp session_event({:closed, reason}, socket), do: socket |> update_ptz(ended()) |> refused(reason)

  defp answered(socket, answer) do
    update_ptz(socket, %{
      presets: answer.presets,
      capabilities: answer.capabilities || socket.assigns.ptz.capabilities
    })
  end

  defp ended, do: %{session: nil, ready?: false, moving?: false, waiting_preset: nil}

  defp parse_move(%{"hold_id" => hold_id, "pan" => pan, "tilt" => tilt, "zoom" => zoom}, capabilities)
       when is_binary(hold_id) and byte_size(hold_id) in 1..64 and pan in -100..100 and tilt in -100..100 and
              zoom in -100..100 do
    supported? =
      (capabilities["pan_tilt"] == true or (pan == 0 and tilt == 0)) and
        (capabilities["zoom"] == true or zoom == 0)

    if supported? and {pan, tilt, zoom} != {0, 0, 0},
      do: {:ok, %{hold_id: hold_id, pan: pan, tilt: tilt, zoom: zoom}},
      else: :error
  end

  defp parse_move(_params, _capabilities), do: :error

  defp update_ptz(socket, changes), do: assign(socket, :ptz, Map.merge(socket.assigns.ptz, changes))

  defp deps(socket) do
    Map.merge(
      %{
        session: PtzSession,
        can_move?: &CameraAccess.fetch_can_move/2,
        find_agent: &AgentCommandBus.camera_ptz_control_session/1
      },
      Map.get(socket.assigns, :ptz_deps, %{})
    )
  end
end
