defmodule ServiceRadarWebNGWeb.Api.CliSessionController do
  @moduledoc """
  JSON API controller for listing and revoking CLI device-code sessions.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.CliSession
  alias ServiceRadarWebNG.Auth.CliSessions
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.Api.UserSessionAuth

  action_fallback ServiceRadarWebNGWeb.Api.FallbackController

  @perm_read_own "cli.session.read_own"
  @perm_read_any "cli.session.read_any"
  @perm_revoke_own "cli.session.revoke_own"
  @perm_revoke_any "cli.session.revoke_any"

  @doc """
  GET /api/v1/cli-sessions
  """
  def index(conn, params) do
    scope = conn.assigns.current_scope

    case RBAC.authorize_current_any(scope, [@perm_read_any, @perm_read_own]) do
      {:ok, refreshed_scope} ->
        can_read_any? = RBAC.can?(refreshed_scope, @perm_read_any)
        requested_user_id = blank_to_nil(params["user_id"])

        cond do
          requested_user_id && not can_read_any? && requested_user_id != refreshed_scope.user.id ->
            forbidden(conn, "Missing #{@perm_read_any} permission")

          can_read_any? ->
            actor = UserSessionAuth.actor_with_permissions(refreshed_scope)

            case CliSessions.list_all(actor: actor) do
              {:ok, rows} ->
                rows =
                  rows
                  |> maybe_filter_user(requested_user_id)
                  |> Enum.sort_by(& &1.issued_at, {:desc, DateTime})

                json(conn, %{
                  scope: "any",
                  sessions: Enum.map(rows, &session_to_json(&1, true))
                })

              {:error, error} ->
                {:error, error}
            end

          true ->
            actor = UserSessionAuth.actor_with_permissions(refreshed_scope)

            case CliSessions.list_active_for_user(refreshed_scope.user.id, actor: actor) do
              {:ok, rows} ->
                rows = Enum.sort_by(rows, & &1.issued_at, {:desc, DateTime})

                json(conn, %{
                  scope: "own",
                  sessions: Enum.map(rows, &session_to_json(&1, false))
                })

              {:error, error} ->
                {:error, error}
            end
        end

      {:error, :permission_revoked} ->
        forbidden(conn, "Missing cli.session.read permission")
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
            json(conn, session_to_json(updated, can_revoke_any?))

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
    end
  end

  defp lookup_session(jti) when is_binary(jti) and jti != "" do
    actor = SystemActor.system(:cli_sessions_api)

    case CliSession.get_by_jti(jti, actor: actor, not_found_error?: false) do
      {:ok, %CliSession{} = session} -> {:ok, session}
      _ -> {:error, :not_found}
    end
  end

  defp lookup_session(_jti), do: {:error, :not_found}

  defp maybe_filter_user(rows, nil), do: rows
  defp maybe_filter_user(rows, user_id), do: Enum.filter(rows, &(&1.user_id == user_id))

  defp session_to_json(%CliSession{} = session, include_user_id?) do
    base = %{
      jti: session.jti,
      client_id: session.client_id,
      scope: session.scope,
      status: Atom.to_string(session.status),
      issued_at: format_datetime(session.issued_at),
      expires_at: format_datetime(session.expires_at),
      last_used_at: format_datetime(session.last_used_at),
      use_count: session.use_count || 0,
      revoked_at: format_datetime(session.revoked_at),
      revoked_by: session.revoked_by
    }

    if include_user_id?, do: Map.put(base, :user_id, session.user_id), else: base
  end

  defp format_datetime(value), do: UserSessionAuth.format_datetime(value)

  defp blank_to_nil(nil), do: nil

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(_value), do: nil

  defp forbidden(conn, message) do
    conn
    |> put_status(:forbidden)
    |> json(%{error: "forbidden", message: message})
  end
end
