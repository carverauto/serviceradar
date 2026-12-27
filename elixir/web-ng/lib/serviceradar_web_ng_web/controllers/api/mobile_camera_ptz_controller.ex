defmodule ServiceRadarWebNGWeb.Api.MobileCameraPtzController do
  @moduledoc """
  RBAC-protected PTZ control endpoints for the mobile apps.

  Every endpoint verifies camera visibility (`devices.cameras.view`) before
  confirming a camera exists, verifies PTZ permission
  (`devices.cameras.ptz.control`) before returning capabilities, presets, or
  controller identity, and delegates active session ownership to
  `ServiceRadarWebNG.CameraPtz.MobileSession`.
  """

  use ServiceRadarWebNGWeb, :controller

  alias Ash.Scope.ToOpts
  alias ServiceRadar.Camera.PtzCapabilities
  alias ServiceRadar.Camera.PtzSession
  alias ServiceRadar.Camera.PtzTarget
  alias ServiceRadarWebNG.CameraPtz.MobileSession
  alias ServiceRadarWebNGWeb.Api.MobileErrors

  @default_prepare_timeout_ms 1_000

  @doc "GET /api/mobile/v1/cameras/:camera_source_id/ptz"
  def show(conn, %{"camera_source_id" => source_id}) do
    conn = private_no_store(conn)
    deps = deps(conn)

    case authorize_request(conn, source_id, deps) do
      {:ok, actor, target, scope, grant_id} ->
        if PtzCapabilities.ptz?(target) do
          render_ptz_status(conn, scope, actor, target, grant_id, deps)
        else
          json(conn, %{
            data: %{
              supported: false,
              capabilities: %{pan_tilt: false, zoom: false, presets: false},
              presets: [],
              controller_name: nil,
              is_controlled_by_me: false
            }
          })
        end

      {:error, reason} ->
        send_error(conn, reason)
    end
  end

  @doc "POST /api/mobile/v1/cameras/:camera_source_id/ptz/move"
  def move(conn, %{"camera_source_id" => source_id} = params) do
    conn = private_no_store(conn)
    deps = deps(conn)

    with {:ok, _actor, target, scope, grant_id} <- authorize_request(conn, source_id, deps),
         :ok <- PtzTarget.controllable(target),
         {:ok, move_map} <- parse_move(params, target.ptz_capabilities),
         :ok <- MobileSession.move(scope, source_id, grant_id, move_map, session_opts(deps)) do
      json(conn, %{data: %{ok: true}})
    else
      {:error, reason} -> send_error(conn, reason)
    end
  end

  @doc "POST /api/mobile/v1/cameras/:camera_source_id/ptz/hold"
  def hold(conn, %{"camera_source_id" => source_id} = params) do
    conn = private_no_store(conn)
    deps = deps(conn)

    with {:ok, actor, _target, _scope, grant_id} <- authorize_request(conn, source_id, deps),
         {:ok, hold_id} <- parse_hold_id(params),
         :ok <- MobileSession.hold(source_id, actor.id, grant_id, hold_id, session_opts(deps)) do
      json(conn, %{data: %{ok: true}})
    else
      {:error, reason} -> send_error(conn, reason)
    end
  end

  @doc "POST /api/mobile/v1/cameras/:camera_source_id/ptz/stop"
  def stop(conn, %{"camera_source_id" => source_id}) do
    conn = private_no_store(conn)
    deps = deps(conn)

    with {:ok, actor, _target, _scope, grant_id} <- authorize_request(conn, source_id, deps),
         :ok <- MobileSession.stop(source_id, actor.id, grant_id, session_opts(deps)) do
      json(conn, %{data: %{ok: true}})
    else
      {:error, reason} -> send_error(conn, reason)
    end
  end

  @doc "POST /api/mobile/v1/cameras/:camera_source_id/ptz/preset"
  def preset(conn, %{"camera_source_id" => source_id} = params) do
    conn = private_no_store(conn)
    deps = deps(conn)

    with {:ok, _actor, target, scope, grant_id} <- authorize_request(conn, source_id, deps),
         :ok <- PtzTarget.controllable(target),
         :ok <- ensure_presets_supported(target),
         {:ok, preset_id} <- parse_preset_id(params),
         :ok <- MobileSession.preset(scope, source_id, grant_id, preset_id, session_opts(deps)) do
      json(conn, %{data: %{ok: true}})
    else
      {:error, reason} -> send_error(conn, reason)
    end
  end

  @doc "POST /api/mobile/v1/cameras/:camera_source_id/ptz/release"
  def release(conn, %{"camera_source_id" => source_id}) do
    conn = private_no_store(conn)
    deps = deps(conn)

    with {:ok, actor, _target, _scope, grant_id} <- authorize_request(conn, source_id, deps),
         :ok <- MobileSession.release(source_id, actor.id, grant_id, session_opts(deps)) do
      json(conn, %{data: %{ok: true}})
    else
      {:error, reason} -> send_error(conn, reason)
    end
  end

  defp render_ptz_status(conn, scope, actor, target, grant_id, deps) do
    source_id = target.camera_source_id
    snapshot = MobileSession.snapshot(source_id, actor.id, grant_id)
    owned_by_caller? = match?({:ok, %{owned_by_caller?: true}}, snapshot)
    controller = resolve_controller(snapshot, deps.ptz_session, source_id)
    {presets, capabilities} = resolve_presets_and_caps(snapshot, scope, target, deps)

    json(conn, %{
      data: %{
        supported: true,
        capabilities: normalize_capabilities(capabilities),
        presets: format_presets(presets),
        controller_name: controller && controller.name,
        is_controlled_by_me: owned_by_caller?
      }
    })
  end

  defp resolve_controller({:ok, %{controller: %{} = controller}}, _ptz_session, _source_id), do: controller
  defp resolve_controller(_snapshot, ptz_session, source_id), do: ptz_session.controller(source_id)

  defp resolve_presets_and_caps(
         {:ok, %{owned_by_caller?: true, presets: presets, capabilities: caps}},
         _scope,
         target,
         _deps
       )
       when is_list(presets) do
    {presets, caps || target.ptz_capabilities}
  end

  defp resolve_presets_and_caps(_snapshot, scope, target, deps) do
    source_id = target.camera_source_id

    case maybe_prepare(scope, source_id, deps) do
      {:ok, prepared} ->
        {Map.get(prepared, :presets, []), Map.get(prepared, :capabilities) || target.ptz_capabilities}

      :none ->
        {[], target.ptz_capabilities}
    end
  end

  defp maybe_prepare(scope, source_id, deps) do
    case deps.ptz_session.prepare(scope, source_id) do
      :ok -> await_prepared(source_id, deps.prepare_timeout_ms)
      _error -> :none
    end
  end

  defp await_prepared(source_id, timeout_ms) do
    receive do
      {:camera_ptz_prepared, ^source_id, %{} = prepared} -> {:ok, prepared}
    after
      timeout_ms -> :none
    end
  end

  defp authorize_request(conn, source_id, deps) do
    scope = conn.assigns[:current_scope]
    grant_id = conn.assigns[:oauth_grant_id]

    with {:ok, _uuid} <- cast_uuid(source_id),
         {:ok, actor} <- fetch_actor(scope),
         {:ok, target} <- deps.load_target.(source_id),
         :ok <- check_viewable(deps, actor, target),
         :ok <- deps.authorize.(actor, target) do
      {:ok, actor, target, scope, grant_id}
    end
  end

  defp cast_uuid(source_id) do
    case Ecto.UUID.cast(source_id) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :invalid_camera_id}
    end
  end

  defp fetch_actor(scope) do
    case ToOpts.get_actor(scope) do
      {:ok, %{id: _id} = actor} -> {:ok, actor}
      _other -> {:error, :unauthorized}
    end
  end

  defp check_viewable(deps, actor, target) do
    if deps.viewable?.(actor, target), do: :ok, else: {:error, :not_found}
  end

  defp parse_move(%{"hold_id" => hold_id, "pan" => pan, "tilt" => tilt, "zoom" => zoom}, capabilities)
       when is_binary(hold_id) and byte_size(hold_id) in 1..64 and is_integer(pan) and pan in -100..100 and
              is_integer(tilt) and tilt in -100..100 and is_integer(zoom) and zoom in -100..100 do
    caps = normalize_capabilities(capabilities)
    supported? = (caps.pan_tilt or (pan == 0 and tilt == 0)) and (caps.zoom or zoom == 0)

    if supported? and {pan, tilt, zoom} != {0, 0, 0} do
      {:ok, %{hold_id: hold_id, pan: pan, tilt: tilt, zoom: zoom}}
    else
      {:error, :invalid_move}
    end
  end

  defp parse_move(_params, _capabilities), do: {:error, :invalid_move}

  defp parse_hold_id(%{"hold_id" => hold_id}) when is_binary(hold_id) and byte_size(hold_id) in 1..64, do: {:ok, hold_id}

  defp parse_hold_id(_params), do: {:error, :invalid_hold_id}

  defp ensure_presets_supported(target) do
    if normalize_capabilities(target.ptz_capabilities).presets do
      :ok
    else
      {:error, :ptz_unsupported}
    end
  end

  defp parse_preset_id(%{"preset_id" => preset_id}) when is_binary(preset_id) do
    trimmed = String.trim(preset_id)
    if byte_size(trimmed) in 1..256, do: {:ok, trimmed}, else: {:error, :invalid_preset_id}
  end

  defp parse_preset_id(_params), do: {:error, :invalid_preset_id}

  defp normalize_capabilities(%{} = caps) do
    %{
      pan_tilt: caps["pan_tilt"] == true or caps[:pan_tilt] == true,
      zoom: caps["zoom"] == true or caps[:zoom] == true,
      presets: caps["presets"] == true or caps[:presets] == true
    }
  end

  defp normalize_capabilities(_caps), do: %{pan_tilt: false, zoom: false, presets: false}

  defp format_presets(presets) when is_list(presets) do
    Enum.flat_map(presets, fn
      %{id: id, name: name} when is_binary(id) and id != "" ->
        [%{id: id, name: to_string(name || id)}]

      %{"id" => id, "name" => name} when is_binary(id) and id != "" ->
        [%{id: id, name: to_string(name || id)}]

      _other ->
        []
    end)
  end

  defp format_presets(_presets), do: []

  defp private_no_store(conn), do: put_resp_header(conn, "cache-control", "private, no-store")

  defp session_opts(deps) do
    Keyword.put_new(deps.mobile_session_opts, :ptz_session, deps.ptz_session)
  end

  defp deps(conn) do
    Map.merge(
      %{
        load_target: &PtzTarget.load/1,
        authorize: &PtzTarget.authorize/2,
        viewable?: &PtzTarget.viewable?/2,
        ptz_session: PtzSession,
        prepare_timeout_ms: @default_prepare_timeout_ms,
        mobile_session_opts: []
      },
      conn.private[:mobile_camera_ptz_deps] || %{}
    )
  end

  defp send_error(conn, :invalid_camera_id), do: MobileErrors.invalid(conn, "Invalid camera source ID")
  defp send_error(conn, :invalid_move), do: MobileErrors.invalid(conn, "Invalid PTZ move parameters")
  defp send_error(conn, :invalid_hold_id), do: MobileErrors.invalid(conn, "Invalid PTZ hold ID")
  defp send_error(conn, :invalid_preset_id), do: MobileErrors.invalid(conn, "Invalid PTZ preset ID")

  defp send_error(conn, :unauthorized) do
    conn |> put_status(401) |> json(%{error: "unauthorized", message: "Authentication required"})
  end

  defp send_error(conn, :forbidden), do: MobileErrors.forbidden(conn, "You do not have permission to control this camera")

  defp send_error(conn, :not_found), do: MobileErrors.not_found(conn)

  defp send_error(conn, {:in_use, controller}) do
    conn
    |> put_status(409)
    |> json(%{
      error: "ptz_controlled_by_other",
      message: "Another operator is controlling this camera.",
      controller_name: controller && controller.name
    })
  end

  defp send_error(conn, :ptz_unsupported) do
    conn
    |> put_status(422)
    |> json(%{error: "ptz_unsupported", message: "This camera does not support PTZ control."})
  end

  defp send_error(conn, :agent_upgrade_required) do
    conn
    |> put_status(422)
    |> json(%{error: "ptz_unsupported", message: "Camera agent upgrade required for PTZ control."})
  end

  defp send_error(conn, :assignment_not_found) do
    conn
    |> put_status(422)
    |> json(%{error: "ptz_unsupported", message: "No PTZ plugin assignment found for this camera."})
  end

  defp send_error(conn, :camera_retired) do
    conn |> put_status(409) |> json(%{error: "camera_retired", message: "This camera has been retired."})
  end

  defp send_error(conn, :camera_missing) do
    conn |> put_status(409) |> json(%{error: "camera_unavailable", message: "This camera is currently unavailable."})
  end

  defp send_error(conn, :agent_offline) do
    conn |> put_status(503) |> json(%{error: "agent_offline", message: "The agent for this camera is offline."})
  end

  defp send_error(conn, :rate_limited) do
    conn |> put_status(429) |> json(%{error: "rate_limited", message: "Too many PTZ requests. Please wait a moment."})
  end

  defp send_error(conn, :preset_not_found) do
    conn |> put_status(404) |> json(%{error: "preset_not_found", message: "PTZ preset not found."})
  end

  defp send_error(conn, :session_closed) do
    conn |> put_status(409) |> json(%{error: "session_closed", message: "PTZ control session is no longer active."})
  end

  defp send_error(conn, :not_ready) do
    conn |> put_status(409) |> json(%{error: "not_ready", message: "PTZ session is still opening."})
  end

  defp send_error(conn, _reason), do: MobileErrors.unavailable(conn)
end
