defmodule ServiceRadarWebNGWeb.Api.CameraRelaySessionController do
  @moduledoc """
  Authenticated API for opening and closing live camera relay sessions.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Camera.RelayPlayback
  alias ServiceRadar.Camera.RelaySession
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.CameraRelayWebRTC
  alias ServiceRadarWebNGWeb.Api.CameraRelayWebRTCController
  alias ServiceRadarWebNGWeb.CameraAccess
  alias ServiceRadarWebNGWeb.CameraLifecycleView
  alias ServiceRadarWebNGWeb.CameraTileProfile
  alias ServiceRadarWebNGWeb.StreamSignIn

  action_fallback ServiceRadarWebNGWeb.Api.FallbackController

  def create(conn, params) do
    with :ok <- require_authenticated(conn),
         :ok <- CameraAccess.authorize_view(get_scope(conn)),
         {:ok, request} <- normalize_create_request(params),
         {:ok, stream_profile_id} <- requested_profile(request, get_scope(conn)),
         {:ok, session} <-
           relay_session_manager().request_open(
             request.camera_source_id,
             stream_profile_id,
             scope: get_scope(conn)
           ) do
      payload =
        session
        |> relay_session_json(conn)
        |> maybe_put_preloaded_webrtc_session(conn, session, request.include_webrtc_offer, get_scope(conn))

      conn
      |> put_status(:created)
      |> json(%{data: payload})
    else
      {:error, :invalid_request, message} ->
        conn
        |> put_status(:bad_request)
        |> json(%{error: "invalid_request", message: message})

      {:error, :camera_retired} ->
        conn
        |> put_status(:conflict)
        |> json(%{error: "camera_retired", message: CameraLifecycleView.relay_refused_message()})

      {:error, {:camera_unavailable, status}} ->
        conn
        |> put_status(:conflict)
        |> json(%{error: "camera_unavailable", message: CameraLifecycleView.unavailable_message(status)})

      {:error, reason} when is_binary(reason) ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "relay_session_unavailable", message: reason})

      {:error, {:agent_offline, _agent_id}} ->
        conn
        |> put_status(:conflict)
        |> json(%{error: "agent_offline", message: "assigned agent is offline"})

      {:error, other} ->
        {:error, other}
    end
  end

  def close(conn, %{"id" => relay_session_id} = params) do
    with :ok <- require_authenticated(conn),
         :ok <- CameraAccess.authorize_view(get_scope(conn)),
         {:ok, normalized_id} <- normalize_uuid_param(relay_session_id, "id"),
         {:ok, session} <-
           relay_session_manager().request_close(
             normalized_id,
             reason: normalize_optional_string(Map.get(params, "reason")),
             scope: get_scope(conn)
           ) do
      json(conn, %{data: relay_session_json(session, conn)})
    else
      {:error, :invalid_request, message} ->
        conn
        |> put_status(:bad_request)
        |> json(%{error: "invalid_request", message: message})

      {:error, reason} when is_binary(reason) ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "relay_session_unavailable", message: reason})

      {:error, {:agent_offline, _agent_id}} ->
        conn
        |> put_status(:conflict)
        |> json(%{error: "agent_offline", message: "assigned agent is offline"})

      {:error, other} ->
        {:error, other}
    end
  end

  def reconcile_close(conn, params) do
    manager = relay_session_manager()
    reconcile(conn, params, &manager.reconcile_close/2)
  end

  def reconcile_open(conn, params) do
    manager = relay_session_manager()
    reconcile(conn, params, &manager.reconcile_open/2)
  end

  def close_observation(conn, params) do
    manager = relay_session_manager()
    observation(conn, params, &manager.close_observation/3)
  end

  def open_observation(conn, params) do
    manager = relay_session_manager()
    observation(conn, params, &manager.open_observation/3)
  end

  defp reconcile(conn, %{"id" => relay_session_id}, dispatch) do
    with :ok <- require_authenticated(conn),
         :ok <- CameraAccess.authorize_view(get_scope(conn)),
         {:ok, id} <- normalize_uuid_param(relay_session_id, "id"),
         {:ok, command_id} <- dispatch.(id, scope: get_scope(conn)) do
      conn
      |> put_status(:accepted)
      |> json(%{data: %{command_id: command_id}})
    else
      error -> recovery_error(conn, error)
    end
  end

  defp observation(conn, %{"id" => relay_session_id, "command_id" => query_id}, read) do
    with :ok <- require_authenticated(conn),
         :ok <- CameraAccess.authorize_view(get_scope(conn)),
         {:ok, id} <- normalize_uuid_param(relay_session_id, "id"),
         {:ok, command_id} <- normalize_uuid_param(query_id, "command_id"),
         {:ok, result} <-
           read.(id, command_id, scope: get_scope(conn)) do
      json(conn, %{data: result})
    else
      error -> recovery_error(conn, error)
    end
  end

  defp recovery_error(conn, {:error, :invalid_request, message}) do
    conn |> put_status(:bad_request) |> json(%{error: "invalid_request", message: message})
  end

  defp recovery_error(conn, {:error, reason})
       when reason in [
              :unknown_stop_identity,
              :invalid_stop_observation,
              :unknown_open_identity,
              :invalid_open_observation
            ] do
    conn |> put_status(:conflict) |> json(%{error: reason})
  end

  defp recovery_error(conn, {:error, {:agent_offline, _agent_id}}) do
    conn |> put_status(:conflict) |> json(%{error: "agent_offline"})
  end

  defp recovery_error(_conn, error), do: error

  def show(conn, %{"id" => relay_session_id}) do
    with :ok <- require_authenticated(conn),
         :ok <- CameraAccess.authorize_view(get_scope(conn)),
         {:ok, normalized_id} <- normalize_uuid_param(relay_session_id, "id"),
         {:ok, session} <- fetch_relay_session_for_scope(normalized_id, get_scope(conn)) do
      json(conn, %{data: relay_session_json(session, conn)})
    else
      {:error, :invalid_request, message} ->
        conn
        |> put_status(:bad_request)
        |> json(%{error: "invalid_request", message: message})

      {:error, :not_found} ->
        conn
        |> put_status(:not_found)
        |> json(%{error: "relay_session_not_found", message: "relay session was not found"})

      {:error, other} ->
        {:error, other}
    end
  end

  def normalize_uuid_param(value, field_name), do: normalize_uuid(value, field_name)

  def fetch_relay_session_for_scope(relay_session_id, scope) do
    fetch_relay_session(relay_session_id, scope)
  end

  # A caller names a profile, or gives the pixel size of the tile that will show
  # the camera and gets the profile that fits it.
  defp normalize_profile(%{"stream_profile_id" => _id} = params), do: named_profile(params)

  defp normalize_profile(%{"tile" => %{"width" => width, "height" => height}})
       when is_integer(width) and width > 0 and is_integer(height) and height > 0,
       do: {:ok, {:tile, %{width: width, height: height}}}

  defp normalize_profile(%{"tile" => _tile}),
    do: {:error, :invalid_request, "tile must have a positive integer width and height"}

  defp normalize_profile(params), do: named_profile(params)

  defp named_profile(params) do
    with {:ok, id} <- normalize_uuid_param(Map.get(params, "stream_profile_id"), "stream_profile_id"),
         do: {:ok, {:id, id}}
  end

  defp requested_profile(%{profile: {:id, id}}, _scope), do: {:ok, id}

  defp requested_profile(%{profile: {:tile, tile}} = request, scope),
    do: CameraTileProfile.resolve(scope, request.camera_source_id, tile)

  defp normalize_create_request(params) when is_map(params) do
    with {:ok, camera_source_id} <-
           normalize_uuid_param(Map.get(params, "camera_source_id"), "camera_source_id"),
         {:ok, profile} <- normalize_profile(params) do
      {:ok,
       %{
         camera_source_id: camera_source_id,
         profile: profile,
         include_webrtc_offer: parse_boolean_param(Map.get(params, "include_webrtc_offer")) == true
       }}
    end
  end

  defp normalize_create_request(_params), do: {:error, :invalid_request, "request body is required"}

  defp normalize_uuid(value, field_name) when is_binary(value) do
    trimmed = String.trim(value)

    case Ecto.UUID.cast(trimmed) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :invalid_request, "#{field_name} must be a valid UUID"}
    end
  end

  defp normalize_uuid(_value, field_name), do: {:error, :invalid_request, "#{field_name} is required"}

  defp normalize_optional_string(value) when is_binary(value) do
    trimmed = String.trim(value)
    if trimmed == "", do: nil, else: trimmed
  end

  defp normalize_optional_string(_value), do: nil

  defp parse_boolean_param(value) when value in [true, false], do: value
  defp parse_boolean_param("true"), do: true
  defp parse_boolean_param("false"), do: false
  defp parse_boolean_param("on"), do: true
  defp parse_boolean_param("1"), do: true
  defp parse_boolean_param("0"), do: false
  defp parse_boolean_param(_value), do: nil

  @doc "A relay session as clients get it."
  def relay_session_json(session, conn) do
    playback_metadata = playback_metadata(session)

    Map.merge(playback_metadata, %{
      id: session.id,
      camera_source_id: session.camera_source_id,
      stream_profile_id: session.stream_profile_id,
      agent_id: session.agent_id,
      gateway_id: session.gateway_id,
      status: format_value(session.status),
      playback_state: relay_playback_state(session),
      viewer_count: Map.get(session, :viewer_count, 0),
      lease_expires_at: format_value(session.lease_expires_at),
      media_ingest_id: session.media_ingest_id,
      viewer_stream_path: relay_viewer_stream_path(session, conn),
      termination_kind: relay_termination_kind(session),
      close_reason: session.close_reason,
      failure_reason: session.failure_reason,
      inserted_at: format_value(session.inserted_at),
      updated_at: format_value(session.updated_at)
    })
  end

  defp playback_metadata(session) when is_map(session) do
    session
    |> Map.merge(CameraRelayWebRTC.metadata(session))
    |> RelayPlayback.browser_metadata()
    |> Map.merge(CameraRelayWebRTC.metadata(session))
  end

  defp playback_metadata(_session) do
    %{}
    |> Map.merge(CameraRelayWebRTC.metadata(%{}))
    |> RelayPlayback.browser_metadata()
    |> Map.merge(CameraRelayWebRTC.metadata(%{}))
  end

  defp format_value(%DateTime{} = value), do: DateTime.to_iso8601(value)
  defp format_value(value) when is_atom(value), do: Atom.to_string(value)
  defp format_value(value), do: value

  defp relay_viewer_stream_path(%{id: relay_session_id}, _conn) when is_binary(relay_session_id) do
    ~p"/v1/camera-relay-sessions/#{relay_session_id}/stream"
  end

  defp relay_viewer_stream_path(_session, _conn), do: nil

  defp relay_termination_kind(session) when is_map(session) do
    Map.get(session, :termination_kind) || Map.get(session, "termination_kind")
  end

  defp relay_playback_state(%{status: status, media_ingest_id: media_ingest_id})
       when status in [:active, "active"] and is_binary(media_ingest_id) and media_ingest_id != "" do
    "ready"
  end

  defp relay_playback_state(%{status: status}) when status in [:requested, :opening, "requested", "opening"],
    do: "pending"

  defp relay_playback_state(%{status: status}) when status in [:closing, "closing"], do: "closing"
  defp relay_playback_state(%{status: status}) when status in [:closed, "closed"], do: "closed"
  defp relay_playback_state(%{status: status}) when status in [:failed, "failed"], do: "failed"
  defp relay_playback_state(_session), do: "pending"

  defp maybe_put_preloaded_webrtc_session(payload, conn, session, true, scope) do
    case maybe_preload_webrtc_session(conn, session, scope) do
      nil -> payload
      webrtc_session -> Map.put(payload, :webrtc_session, webrtc_session)
    end
  end

  defp maybe_put_preloaded_webrtc_session(payload, _conn, _session, _include?, _scope), do: payload

  defp maybe_preload_webrtc_session(conn, %{id: relay_session_id} = session, scope) when is_binary(relay_session_id) do
    if CameraRelayWebRTC.enabled?() and relay_playback_state(session) == "ready" do
      case CameraRelayWebRTC.create_session(relay_session_id, scope: scope) do
        {:ok, %{viewer_session_id: viewer_session_id, offer_sdp: offer_sdp} = signal_session}
        when is_binary(viewer_session_id) and viewer_session_id != "" and
               is_binary(offer_sdp) and offer_sdp != "" ->
          case StreamSignIn.check(conn, scope.user.id).() do
            :ok ->
              CameraRelayWebRTCController.create_session_json(relay_session_id, signal_session)

            {:error, _reason} ->
              _ = CameraRelayWebRTC.close_session(relay_session_id, viewer_session_id, scope: scope)
              nil
          end

        _other ->
          nil
      end
    end
  rescue
    _error -> nil
  end

  defp maybe_preload_webrtc_session(_conn, _session, _scope), do: nil

  defp relay_session_manager do
    Application.get_env(
      :serviceradar_web_ng,
      :camera_relay_session_manager,
      ServiceRadar.Camera.RelaySessionManager
    )
  end

  defp fetch_relay_session(relay_session_id, scope) do
    fetcher =
      Application.get_env(
        :serviceradar_web_ng,
        :camera_relay_session_fetcher,
        fn session_id, ash_opts ->
          RelaySession.get_by_id(session_id, Keyword.put(ash_opts, :not_found_error?, false))
        end
      )

    case fetcher.(relay_session_id, scope: scope) do
      {:ok, nil} -> {:error, :not_found}
      other -> other
    end
  end

  defp get_scope(conn) do
    conn.assigns[:current_scope]
  end

  defp require_authenticated(conn) do
    case conn.assigns[:current_scope] do
      %Scope{user: user} when not is_nil(user) -> :ok
      _ -> {:error, :unauthorized}
    end
  end
end
