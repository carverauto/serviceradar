defmodule ServiceRadarWebNGWeb.Api.CliSessionController do
  @moduledoc """
  JSON API controller for listing and revoking CLI device-code sessions.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.CliSession
  alias ServiceRadar.Identity.RevokedToken
  alias ServiceRadarWebNG.Auth.CliSessions
  alias ServiceRadarWebNG.Auth.TokenRevocation
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.Api.UserSessionAuth

  require Ash.Query

  action_fallback ServiceRadarWebNGWeb.Api.FallbackController

  @perm_read_own "cli.session.read_own"
  @perm_read_any "cli.session.read_any"
  @perm_revoke_own "cli.session.revoke_own"
  @perm_revoke_any "cli.session.revoke_any"
  @default_limit 100
  @max_limit 500

  @doc """
  GET /api/v1/cli-sessions
  """
  def index(conn, params) do
    scope = conn.assigns.current_scope

    with {:ok, refreshed_scope} <- RBAC.authorize_current_any(scope, [@perm_read_any, @perm_read_own]),
         {:ok, limit} <- parse_limit(params["limit"]),
         {:ok, requested_user_id} <- parse_user_id_filter(params["user_id"]) do
      can_read_any? = RBAC.can?(refreshed_scope, @perm_read_any)
      actor = UserSessionAuth.actor_with_permissions(refreshed_scope)

      cond do
        requested_user_id && not can_read_any? && requested_user_id != refreshed_scope.user.id ->
          forbidden(conn, "Missing #{@perm_read_any} permission")

        can_read_any? ->
          respond_sessions(conn, "any", list_any(actor, requested_user_id, limit))

        true ->
          respond_sessions(conn, "own", list_own(actor, refreshed_scope.user.id, limit))
      end
    else
      {:error, :permission_revoked} ->
        forbidden(conn, "Missing cli.session.read permission")

      {:error, :invalid_limit} ->
        conn
        |> put_status(:bad_request)
        |> json(%{error: "invalid_limit", message: "limit must be an integer between 1 and #{@max_limit}"})

      {:error, :invalid_user_id} ->
        conn
        |> put_status(:bad_request)
        |> json(%{error: "invalid_user_id", message: "user_id must be a valid UUID"})
    end
  end

  @doc """
  DELETE /api/v1/cli-sessions/:jti
  """
  def delete(conn, %{"jti" => jti}) do
    scope = conn.assigns.current_scope

    with {:ok, refreshed_scope} <- RBAC.authorize_current_any(scope, [@perm_revoke_any, @perm_revoke_own]),
         {:ok, %CliSession{} = session} <- lookup_session(jti) do
      can_revoke_any? = RBAC.can?(refreshed_scope, @perm_revoke_any)
      own_session? = session.user_id == refreshed_scope.user.id and RBAC.can?(refreshed_scope, @perm_revoke_own)

      if can_revoke_any? or own_session? do
        actor = UserSessionAuth.actor_with_permissions(refreshed_scope)

        case CliSessions.revoke(session, actor: actor) do
          {:ok, updated} ->
            json(conn, session_to_json(updated, nil, can_revoke_any?))

          {:error, :revocation_unavailable} ->
            conn
            |> put_status(:service_unavailable)
            |> json(%{
              error: "temporarily_unavailable",
              message: "The CLI session could not be revoked. Try again."
            })

          {:error, error} ->
            {:error, error}
        end
      else
        forbidden(conn, "You cannot revoke this CLI session")
      end
    else
      {:error, :permission_revoked} ->
        forbidden(conn, "Missing cli.session.revoke permission")

      {:error, :not_found} ->
        {:error, :not_found}

      {:error, error} ->
        {:error, error}
    end
  end

  defp lookup_session(jti) when is_binary(jti) and jti != "" do
    actor = SystemActor.system(:cli_sessions_api)

    case CliSession.get_by_jti(jti, actor: actor, not_found_error?: false) do
      {:ok, %CliSession{} = session} -> {:ok, session}
      {:ok, nil} -> {:error, :not_found}
      {:error, error} -> {:error, error}
    end
  end

  defp lookup_session(_jti), do: {:error, :not_found}

  defp list_any(actor, requested_user_id, limit) do
    query =
      CliSession
      |> Ash.Query.for_read(:read, %{}, actor: actor)
      |> maybe_filter_user_query(requested_user_id)
      |> Ash.Query.sort(issued_at: :desc)
      |> Ash.Query.limit(limit)

    with {:ok, rows} <- Ash.read(query, actor: actor),
         {:ok, cutoffs} <- revocation_cutoffs(rows) do
      {:ok, Enum.map(rows, &session_to_json(&1, Map.get(cutoffs, &1.user_id), true))}
    end
  end

  defp list_own(actor, user_id, limit) do
    with {:ok, cutoff} <- revocation_cutoff(user_id) do
      query =
        CliSession
        |> Ash.Query.for_read(:active_by_user, %{user_id: user_id}, actor: actor)
        |> Ash.Query.filter(expires_at > now())
        |> maybe_issued_since(cutoff)
        |> Ash.Query.sort(issued_at: :desc)
        |> Ash.Query.limit(limit)

      with {:ok, rows} <- Ash.read(query, actor: actor) do
        {:ok, Enum.map(rows, &session_to_json(&1, cutoff, false))}
      end
    end
  end

  defp respond_sessions(conn, scope_label, {:ok, sessions}) do
    json(conn, %{scope: scope_label, sessions: sessions})
  end

  defp respond_sessions(conn, _scope_label, {:error, :revocation_unavailable}) do
    conn
    |> put_status(:service_unavailable)
    |> json(%{error: "temporarily_unavailable", message: "CLI sessions could not be loaded. Try again."})
  end

  defp respond_sessions(_conn, _scope_label, {:error, error}), do: {:error, error}

  defp revocation_cutoffs(rows) do
    rows
    |> Enum.map(& &1.user_id)
    |> Enum.uniq()
    |> Enum.reduce_while({:ok, %{}}, fn user_id, {:ok, acc} ->
      case revocation_cutoff(user_id) do
        {:ok, cutoff} -> {:cont, {:ok, Map.put(acc, user_id, cutoff)}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp revocation_cutoff(user_id) do
    case TokenRevocation.get_revocation_info(RevokedToken.user_marker_jti(user_id)) do
      {:ok, %{revoked_before: %DateTime{} = cutoff}} -> {:ok, cutoff}
      {:ok, _entry} -> {:ok, nil}
      :not_found -> {:ok, nil}
      {:error, _} -> {:error, :revocation_unavailable}
    end
  end

  defp maybe_issued_since(query, nil), do: query
  defp maybe_issued_since(query, cutoff), do: Ash.Query.filter(query, issued_at >= ^cutoff)

  defp maybe_filter_user_query(query, nil), do: query

  defp maybe_filter_user_query(query, user_id) do
    Ash.Query.filter(query, user_id == ^user_id)
  end

  defp parse_user_id_filter(nil), do: {:ok, nil}

  defp parse_user_id_filter(value) when is_binary(value) do
    case String.trim(value) do
      "" ->
        {:ok, nil}

      trimmed ->
        case UserSessionAuth.cast_uuid(trimmed) do
          {:ok, uuid} -> {:ok, uuid}
          {:error, :invalid_uuid} -> {:error, :invalid_user_id}
        end
    end
  end

  defp parse_user_id_filter(_value), do: {:error, :invalid_user_id}

  defp parse_limit(nil), do: {:ok, @default_limit}
  defp parse_limit(""), do: {:ok, @default_limit}

  defp parse_limit(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} when n in 1..@max_limit -> {:ok, n}
      _ -> {:error, :invalid_limit}
    end
  end

  defp parse_limit(n) when is_integer(n) and n in 1..@max_limit, do: {:ok, n}
  defp parse_limit(_), do: {:error, :invalid_limit}

  defp session_to_json(%CliSession{} = session, cutoff, include_user_id?) do
    base = %{
      jti: session.jti,
      client_id: session.client_id,
      scope: session.scope,
      status: session_status(session, cutoff),
      issued_at: format_datetime(session.issued_at),
      expires_at: format_datetime(session.expires_at),
      last_used_at: format_datetime(session.last_used_at),
      use_count: session.use_count || 0,
      revoked_at: format_datetime(session.revoked_at),
      revoked_by: session.revoked_by
    }

    if include_user_id?, do: Map.put(base, :user_id, session.user_id), else: base
  end

  defp session_status(%CliSession{status: :active} = session, cutoff) do
    cond do
      not DateTime.after?(session.expires_at, DateTime.utc_now()) -> "expired"
      cutoff && DateTime.before?(session.issued_at, cutoff) -> "revoked"
      true -> "active"
    end
  end

  defp session_status(%CliSession{status: status}, _cutoff), do: Atom.to_string(status)

  defp format_datetime(value), do: UserSessionAuth.format_datetime(value)

  defp forbidden(conn, message) do
    conn
    |> put_status(:forbidden)
    |> json(%{error: "forbidden", message: message})
  end
end
