defmodule ServiceRadarWebNGWeb.Api.McpSessionController do
  @moduledoc """
  JSON API controller for listing and revoking the signed-in user's MCP OAuth grants.
  Requires an interactive user session (`typ: "api"` tokens and static API keys are rejected).
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.Constants
  alias ServiceRadar.Identity.McpOAuthGrant
  alias ServiceRadarWebNG.OAuth.Server
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.Api.UserSessionAuth
  alias ServiceRadarWebNGWeb.FeatureFlags

  action_fallback ServiceRadarWebNGWeb.Api.FallbackController

  @client_id "serviceradar-mcp"
  @mcp_manage_permission Constants.mcp_manage_permission()

  @doc """
  GET /api/v1/mcp-sessions
  """
  def index(conn, _params) do
    scope = conn.assigns.current_scope

    with {:ok, refreshed_scope} <- RBAC.authorize_current(scope, [@mcp_manage_permission]),
         actor = UserSessionAuth.actor_with_permissions(refreshed_scope),
         {:ok, rows} <-
           McpOAuthGrant.list_by_user(refreshed_scope.user.id,
             actor: actor,
             query: [filter: [client_id: @client_id]]
           ) do
      grants =
        rows
        |> Enum.sort_by(& &1.inserted_at, {:desc, DateTime})
        |> Enum.map(&grant_to_json/1)

      json(conn, %{
        mcp_enabled: FeatureFlags.mcp_enabled?(),
        sessions: grants
      })
    else
      {:error, :permission_revoked} ->
        forbidden(conn, "You don't have permission to manage MCP sessions.")

      {:error, error} ->
        {:error, error}
    end
  end

  @doc """
  DELETE /api/v1/mcp-sessions/:id
  """
  def delete(conn, %{"id" => id}) do
    scope = conn.assigns.current_scope

    with {:ok, refreshed_scope} <- RBAC.authorize_current(scope, [@mcp_manage_permission]),
         {:ok, grant_id} <- UserSessionAuth.cast_uuid(id),
         {:ok, %McpOAuthGrant{} = grant} <- fetch_mcp_grant(grant_id) do
      if grant.user_id == refreshed_scope.user.id do
        case Server.revoke_grant(grant,
               actor_id: refreshed_scope.user.id,
               user_id: refreshed_scope.user.id,
               route: "/api/v1/mcp-sessions"
             ) do
          :ok ->
            json(conn, %{status: "revoked", id: grant.id})

          {:error, :temporarily_unavailable} ->
            conn
            |> put_status(:service_unavailable)
            |> json(%{error: "temporarily_unavailable", message: "The grant could not be revoked. Try again."})
        end
      else
        forbidden(conn, "You cannot revoke this grant.")
      end
    else
      {:error, :permission_revoked} ->
        forbidden(conn, "You don't have permission to manage MCP sessions.")

      {:error, :invalid_uuid} ->
        {:error, :not_found}

      {:error, :not_found} ->
        {:error, :not_found}

      {:error, error} ->
        {:error, error}
    end
  end

  defp fetch_mcp_grant(id) do
    actor = SystemActor.system(:mcp_sessions_api)

    case McpOAuthGrant.get_by_id(id, actor: actor, not_found_error?: false) do
      {:ok, %McpOAuthGrant{client_id: @client_id} = grant} -> {:ok, grant}
      {:ok, _missing_or_other_client} -> {:error, :not_found}
      {:error, error} -> {:error, error}
    end
  end

  defp grant_to_json(%McpOAuthGrant{} = grant) do
    %{
      id: grant.id,
      client_id: grant.client_id,
      scope: grant.scope,
      auth_method: Atom.to_string(grant.auth_method),
      status: if(is_nil(grant.revoked_at), do: "active", else: "revoked"),
      inserted_at: format_datetime(grant.inserted_at),
      last_used_at: format_datetime(grant.last_used_at),
      revoked_at: format_datetime(grant.revoked_at)
    }
  end

  defp format_datetime(value), do: UserSessionAuth.format_datetime(value)

  defp forbidden(conn, message) do
    conn
    |> put_status(:forbidden)
    |> json(%{error: "forbidden", message: message})
  end
end
