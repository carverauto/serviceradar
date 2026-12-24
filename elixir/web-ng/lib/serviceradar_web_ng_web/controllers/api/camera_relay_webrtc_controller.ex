defmodule ServiceRadarWebNGWeb.Api.CameraRelayWebRTCController do
  @moduledoc """
  Authenticated API for relay-scoped WebRTC signaling.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadarWebNG.CameraRelayWebRTC
  alias ServiceRadarWebNGWeb.Api.CameraRelaySessionController
  alias ServiceRadarWebNGWeb.CameraAccess
  alias ServiceRadarWebNGWeb.StreamSignIn

  action_fallback ServiceRadarWebNGWeb.Api.FallbackController

  def create_session(conn, %{"id" => relay_session_id}) do
    with :ok <- require_authenticated(conn),
         :ok <- CameraAccess.authorize_view(get_scope(conn)),
         {:ok, normalized_id} <- CameraRelaySessionController.normalize_uuid_param(relay_session_id, "id") do
      scope = get_scope(conn)

      case CameraRelaySessionController.fetch_relay_session_for_scope(normalized_id, scope) do
        {:ok, relay_session} ->
          case start_viewer(conn, normalized_id, scope) do
            {:ok, signal_session} ->
              conn
              |> put_status(:created)
              |> json(%{data: create_session_json(normalized_id, signal_session)})

            {:error, :not_found} ->
              render_missing_or_activating(conn, relay_session)

            {:error, :viewer_session_not_found} ->
              conn
              |> put_status(:not_found)
              |> json(%{
                error: "viewer_session_not_found",
                message: "webrtc viewer session was not found"
              })

            {:error, reason} when is_binary(reason) ->
              conn
              |> put_status(:unprocessable_entity)
              |> json(%{error: "webrtc_unavailable", message: reason})

            {:error, other} ->
              {:error, other}
          end

        {:error, :not_found} ->
          render_missing_or_activating(conn, nil)

        {:error, other} ->
          {:error, other}
      end
    else
      {:error, :invalid_request, message} ->
        conn
        |> put_status(:bad_request)
        |> json(%{error: "invalid_request", message: message})

      {:error, other} ->
        {:error, other}
    end
  end

  def submit_answer(conn, %{"id" => relay_session_id, "viewer_session_id" => viewer_session_id} = params) do
    with :ok <- require_authenticated(conn),
         :ok <- CameraAccess.authorize_view(get_scope(conn)),
         {:ok, normalized_relay_id} <-
           CameraRelaySessionController.normalize_uuid_param(relay_session_id, "id"),
         {:ok, normalized_viewer_session_id} <-
           CameraRelaySessionController.normalize_uuid_param(viewer_session_id, "viewer_session_id"),
         {:ok, answer_sdp} <- normalize_required_string(Map.get(params, "sdp"), "sdp"),
         {:ok, _session} <-
           CameraRelaySessionController.fetch_relay_session_for_scope(normalized_relay_id, get_scope(conn)),
         {:ok, result} <-
           CameraRelayWebRTC.submit_answer(
             normalized_relay_id,
             normalized_viewer_session_id,
             answer_sdp,
             scope: get_scope(conn)
           ) do
      json(conn, %{data: Map.merge(%{relay_session_id: normalized_relay_id}, stringify_keys(result))})
    else
      error -> render_signal_error(conn, error)
    end
  end

  @max_ice_candidate_batch 32

  def add_candidate(conn, %{"id" => relay_session_id, "viewer_session_id" => viewer_session_id} = params) do
    with :ok <- require_authenticated(conn),
         :ok <- CameraAccess.authorize_view(get_scope(conn)),
         {:ok, normalized_relay_id} <-
           CameraRelaySessionController.normalize_uuid_param(relay_session_id, "id"),
         {:ok, normalized_viewer_session_id} <-
           CameraRelaySessionController.normalize_uuid_param(viewer_session_id, "viewer_session_id"),
         {:ok, candidates} <- normalize_candidates(params),
         scope = get_scope(conn),
         {:ok, _session} <-
           CameraRelaySessionController.fetch_relay_session_for_scope(normalized_relay_id, scope),
         {:ok, result} <-
           add_ice_candidates(normalized_relay_id, normalized_viewer_session_id, candidates, scope) do
      json(conn, %{data: Map.merge(%{relay_session_id: normalized_relay_id}, stringify_keys(result))})
    else
      error -> render_signal_error(conn, error)
    end
  end

  # Polled by the browser until it connects: the sink keeps trickling its ICE
  # candidates after the offer, and the browser needs every one of them.
  def show_session(conn, %{"id" => relay_session_id, "viewer_session_id" => viewer_session_id}) do
    with :ok <- require_authenticated(conn),
         :ok <- CameraAccess.authorize_view(get_scope(conn)),
         {:ok, normalized_relay_id} <-
           CameraRelaySessionController.normalize_uuid_param(relay_session_id, "id"),
         {:ok, normalized_viewer_session_id} <-
           CameraRelaySessionController.normalize_uuid_param(viewer_session_id, "viewer_session_id"),
         {:ok, _session} <-
           CameraRelaySessionController.fetch_relay_session_for_scope(normalized_relay_id, get_scope(conn)),
         {:ok, result} <-
           CameraRelayWebRTC.get_session(
             normalized_relay_id,
             normalized_viewer_session_id,
             scope: get_scope(conn)
           ) do
      json(conn, %{data: Map.merge(%{relay_session_id: normalized_relay_id}, stringify_keys(result))})
    else
      error -> render_signal_error(conn, error)
    end
  end

  def close_session(conn, %{"id" => relay_session_id, "viewer_session_id" => viewer_session_id}) do
    with :ok <- require_authenticated(conn),
         :ok <- CameraAccess.authorize_view(get_scope(conn)),
         {:ok, normalized_relay_id} <-
           CameraRelaySessionController.normalize_uuid_param(relay_session_id, "id"),
         {:ok, normalized_viewer_session_id} <-
           CameraRelaySessionController.normalize_uuid_param(viewer_session_id, "viewer_session_id"),
         {:ok, _session} <-
           CameraRelaySessionController.fetch_relay_session_for_scope(normalized_relay_id, get_scope(conn)),
         {:ok, result} <-
           CameraRelayWebRTC.close_session(
             normalized_relay_id,
             normalized_viewer_session_id,
             scope: get_scope(conn)
           ) do
      json(conn, %{data: Map.merge(%{"relay_session_id" => normalized_relay_id}, stringify_keys(result))})
    else
      error -> render_signal_error(conn, error)
    end
  end

  defp render_signal_error(conn, {:error, :invalid_request, message}) do
    conn
    |> put_status(:bad_request)
    |> json(%{error: "invalid_request", message: message})
  end

  defp render_signal_error(conn, {:error, :not_found}) do
    conn
    |> put_status(:not_found)
    |> json(%{error: "relay_session_not_found", message: "relay session was not found"})
  end

  defp render_signal_error(conn, {:error, :viewer_session_not_found}) do
    conn
    |> put_status(:not_found)
    |> json(%{error: "viewer_session_not_found", message: "webrtc viewer session was not found"})
  end

  defp render_signal_error(conn, {:error, reason}) when is_binary(reason) do
    conn
    |> put_status(:unprocessable_entity)
    |> json(%{error: "webrtc_unavailable", message: reason})
  end

  defp render_signal_error(_conn, {:error, other}), do: {:error, other}

  @doc "A new viewer session as clients get it."
  def create_session_json(relay_session_id, signal_session) do
    signal_session
    |> stringify_keys()
    |> Map.merge(%{
      "relay_session_id" => relay_session_id,
      "transport" => CameraRelayWebRTC.transport_name(),
      "signaling_path" => CameraRelayWebRTC.signaling_path(relay_session_id)
    })
  end

  defp render_missing_or_activating(conn, %{status: status})
       when status in [:requested, :opening, "requested", "opening"] do
    conn
    |> put_status(:conflict)
    |> json(%{
      error: "relay_session_activating",
      message: "relay session is still activating"
    })
  end

  defp render_missing_or_activating(conn, _relay_session) do
    conn
    |> put_status(:not_found)
    |> json(%{error: "relay_session_not_found", message: "relay session was not found"})
  end

  defp add_ice_candidates(relay_session_id, viewer_session_id, candidates, scope) do
    Enum.reduce_while(candidates, {:ok, %{}}, fn candidate, _acc ->
      case CameraRelayWebRTC.add_ice_candidate(relay_session_id, viewer_session_id, candidate, scope: scope) do
        {:ok, result} -> {:cont, {:ok, result}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp normalize_candidates(%{"candidates" => candidates}) when is_list(candidates) do
    cond do
      candidates == [] ->
        {:error, :invalid_request, "candidates must be a non-empty list"}

      length(candidates) > @max_ice_candidate_batch ->
        {:error, :invalid_request, "candidates exceeds maximum batch size of #{@max_ice_candidate_batch}"}

      true ->
        candidates
        |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
          case normalize_candidate_item(item) do
            {:ok, normalized} -> {:cont, {:ok, [normalized | acc]}}
            {:error, _, _} = error -> {:halt, error}
          end
        end)
        |> case do
          {:ok, normalized} -> {:ok, Enum.reverse(normalized)}
          error -> error
        end
    end
  end

  defp normalize_candidates(%{"candidates" => _other}) do
    {:error, :invalid_request, "candidates must be a non-empty list"}
  end

  defp normalize_candidates(params) do
    case normalize_candidate_item(Map.get(params, "candidate")) do
      {:ok, normalized} -> {:ok, [normalized]}
      error -> error
    end
  end

  defp normalize_candidate_item(%{} = candidate), do: {:ok, candidate}

  defp normalize_candidate_item(candidate) when is_binary(candidate) do
    normalized = String.trim(candidate)

    if normalized == "" do
      {:error, :invalid_request, "candidate is required"}
    else
      {:ok, %{"candidate" => normalized}}
    end
  end

  defp normalize_candidate_item(_other), do: {:error, :invalid_request, "candidate is required"}

  defp normalize_required_string(value, field_name) when is_binary(value) do
    trimmed = String.trim(value)
    if trimmed == "", do: {:error, :invalid_request, "#{field_name} is required"}, else: {:ok, trimmed}
  end

  defp normalize_required_string(_value, field_name), do: {:error, :invalid_request, "#{field_name} is required"}

  defp stringify_keys(%{} = map), do: Map.new(map, fn {key, value} -> {to_string(key), value} end)
  defp stringify_keys(_other), do: %{}

  defp get_scope(conn), do: conn.assigns[:current_scope]

  # The viewer ends with the user's sign-ins only once it exists, so the sign-in is
  # asked about again after that.
  defp start_viewer(conn, relay_session_id, scope) do
    with {:ok, %{viewer_session_id: viewer_session_id}} = started <-
           CameraRelayWebRTC.create_session(relay_session_id, scope: scope) do
      case StreamSignIn.check(conn, scope.user.id).() do
        :ok ->
          started

        {:error, _reason} ->
          _ = CameraRelayWebRTC.close_session(relay_session_id, viewer_session_id, scope: scope)
          {:error, :unauthorized}
      end
    end
  end

  defp require_authenticated(conn) do
    case conn.assigns[:current_scope] do
      %ServiceRadarWebNG.Accounts.Scope{user: user} when not is_nil(user) -> :ok
      _ -> {:error, :unauthorized}
    end
  end
end
