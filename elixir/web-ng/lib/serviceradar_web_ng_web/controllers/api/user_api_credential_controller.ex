defmodule ServiceRadarWebNGWeb.Api.UserApiCredentialController do
  @moduledoc """
  JSON API controller for self-service OAuth2 API credentials and `docs.search`
  client credentials.

  Enforces interactive user sessions (`typ: "api"` tokens and static API keys are
  rejected by `:interactive_user_only`), `settings.api_credentials.manage`, strict
  self-only ownership (`client.user_id == scope.user.id`), `Accounts.sudo_mode?/2`
  + `BrowserApproval.client_credentials` on secret minting/rotation/mutation, and
  separate `revoke` (`POST .../revoke`) vs `delete` (`DELETE .../:id`) actions.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.Constants
  alias ServiceRadar.Identity.OAuthClient
  alias ServiceRadar.Identity.OAuthClient.Credentials
  alias ServiceRadarWebNG.Api.OauthScopes
  alias ServiceRadarWebNG.OAuth.IdP
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.Api.UserSessionAuth
  alias ServiceRadarWebNGWeb.BrowserApproval

  require Ash.Query

  action_fallback ServiceRadarWebNGWeb.Api.FallbackController

  @api_credentials_permission Constants.api_credentials_manage_permission()

  # --- Personal OAuth API Credentials ---

  @doc """
  GET /api/v1/user/api-credentials
  """
  def index(conn, _params) do
    scope = conn.assigns.current_scope

    with {:ok, refreshed_scope} <- RBAC.authorize_current(scope, [@api_credentials_permission]),
         {:ok, clients} <- OAuthClient.list_by_user(refreshed_scope.user.id, actor: refreshed_scope.user) do
      json(conn, %{clients: Enum.map(clients, &client_to_json/1)})
    else
      {:error, :permission_revoked} ->
        forbidden(conn, "forbidden", "You don't have permission to manage API credentials.")

      {:error, error} ->
        {:error, error}
    end
  end

  @doc """
  POST /api/v1/user/api-credentials
  """
  def create(conn, params) do
    scope = conn.assigns.current_scope

    with {:ok, refreshed_scope} <- RBAC.authorize_current(scope, [@api_credentials_permission]),
         :ok <- require_sudo(conn),
         {:ok, name} <- parse_name(params["name"]),
         {:ok, scopes} <- parse_scopes(Map.fetch(params, "scopes")),
         {:ok, description} <- parse_description(params["description"]) do
      user = refreshed_scope.user
      idp = IdP.from_conn(conn)

      create_fn = fn ->
        Credentials.create_client(user.id,
          name: name,
          description: description,
          scopes: scopes,
          actor: user
        )
      end

      case BrowserApproval.client_credentials(user, idp, create_fn) do
        {:ok, client, raw_secret} ->
          conn
          |> put_status(:created)
          |> json(%{
            client: client_to_json(client),
            client_secret: raw_secret
          })

        {:error, message} when is_binary(message) ->
          forbidden(conn, "session_approval_denied", message)

        {:error, error} ->
          {:error, error}
      end
    else
      {:error, :permission_revoked} ->
        forbidden(conn, "forbidden", "You don't have permission to manage API credentials.")

      {:error, :sudo_mode_required} ->
        forbidden(conn, "sudo_mode_required", "Sudo mode required. Please re-authenticate.")

      {:error, field, message} ->
        unprocessable(conn, field, message)
    end
  end

  @doc """
  POST /api/v1/user/api-credentials/:id/revoke
  """
  def revoke(conn, %{"id" => id}) do
    scope = conn.assigns.current_scope

    with {:ok, refreshed_scope} <- RBAC.authorize_current(scope, [@api_credentials_permission]),
         :ok <- require_sudo(conn),
         {:ok, client_id} <- UserSessionAuth.cast_uuid(id),
         {:ok, %OAuthClient{} = client} <- find_own_personal_client(client_id, refreshed_scope.user),
         {:ok, updated} <- OAuthClient.revoke(client, %{}, actor: refreshed_scope.user) do
      json(conn, client_to_json(updated))
    else
      {:error, :permission_revoked} ->
        forbidden(conn, "forbidden", "You don't have permission to manage API credentials.")

      {:error, :sudo_mode_required} ->
        forbidden(conn, "sudo_mode_required", "Sudo mode required. Please re-authenticate.")

      {:error, :invalid_uuid} ->
        {:error, :not_found}

      {:error, :not_found} ->
        {:error, :not_found}

      {:error, error} ->
        {:error, error}
    end
  end

  @doc """
  DELETE /api/v1/user/api-credentials/:id
  """
  def delete(conn, %{"id" => id}) do
    scope = conn.assigns.current_scope

    with {:ok, refreshed_scope} <- RBAC.authorize_current(scope, [@api_credentials_permission]),
         :ok <- require_sudo(conn),
         {:ok, client_id} <- UserSessionAuth.cast_uuid(id),
         {:ok, %OAuthClient{} = client} <- find_own_personal_client(client_id, refreshed_scope.user),
         :ok <- OAuthClient.destroy(client, actor: refreshed_scope.user) do
      json(conn, %{status: "deleted", id: client.id})
    else
      {:error, :permission_revoked} ->
        forbidden(conn, "forbidden", "You don't have permission to manage API credentials.")

      {:error, :sudo_mode_required} ->
        forbidden(conn, "sudo_mode_required", "Sudo mode required. Please re-authenticate.")

      {:error, :invalid_uuid} ->
        {:error, :not_found}

      {:error, :not_found} ->
        {:error, :not_found}

      {:error, error} ->
        {:error, error}
    end
  end

  # --- Docs Search Credentials (`docs.search`) ---

  @doc """
  GET /api/v1/user/docs-search-credentials
  """
  def index_docs_search(conn, _params) do
    scope = conn.assigns.current_scope

    with {:ok, refreshed_scope} <- RBAC.authorize_current(scope, [@api_credentials_permission]),
         {:ok, clients} <- refreshed_scope |> own_docs_search_query() |> Ash.read(scope: refreshed_scope) do
      json(conn, %{clients: Enum.map(clients, &client_to_json/1)})
    else
      {:error, :permission_revoked} ->
        forbidden(conn, "forbidden", "You don't have permission to manage API credentials.")

      {:error, error} ->
        {:error, error}
    end
  end

  @doc """
  POST /api/v1/user/docs-search-credentials
  """
  def create_docs_search(conn, params) do
    scope = conn.assigns.current_scope

    with {:ok, refreshed_scope} <- RBAC.authorize_current(scope, [@api_credentials_permission]),
         :ok <- require_sudo(conn),
         {:ok, name} <- parse_name(params["name"]),
         {:ok, description} <- parse_description(params["description"]) do
      user = refreshed_scope.user
      idp = IdP.from_conn(conn)

      create_fn = fn ->
        Credentials.create_docs_search_client(user.id,
          name: name,
          description: description,
          scope: refreshed_scope
        )
      end

      case BrowserApproval.client_credentials(user, idp, create_fn) do
        {:ok, client, raw_secret} ->
          conn
          |> put_status(:created)
          |> json(%{
            client: client_to_json(client),
            client_secret: raw_secret
          })

        {:error, message} when is_binary(message) ->
          forbidden(conn, "session_approval_denied", message)

        {:error, error} ->
          {:error, error}
      end
    else
      {:error, :permission_revoked} ->
        forbidden(conn, "forbidden", "You don't have permission to manage API credentials.")

      {:error, :sudo_mode_required} ->
        forbidden(conn, "sudo_mode_required", "Sudo mode required. Please re-authenticate.")

      {:error, field, message} ->
        unprocessable(conn, field, message)
    end
  end

  @doc """
  POST /api/v1/user/docs-search-credentials/:id/rotate
  """
  def rotate_docs_search(conn, %{"id" => id}) do
    scope = conn.assigns.current_scope

    with {:ok, refreshed_scope} <- RBAC.authorize_current(scope, [@api_credentials_permission]),
         :ok <- require_sudo(conn),
         {:ok, client_id} <- UserSessionAuth.cast_uuid(id),
         {:ok, %OAuthClient{} = client} <- find_own_docs_search_client(client_id, refreshed_scope) do
      idp = IdP.from_conn(conn)
      rotate_fn = fn -> Credentials.rotate_docs_search_client(client, scope: refreshed_scope) end

      case BrowserApproval.client_credentials(refreshed_scope.user, idp, rotate_fn) do
        {:ok, updated, raw_secret} ->
          json(conn, %{
            client: client_to_json(updated),
            client_secret: raw_secret
          })

        {:error, message} when is_binary(message) ->
          forbidden(conn, "session_approval_denied", message)

        {:error, error} ->
          {:error, error}
      end
    else
      {:error, :permission_revoked} ->
        forbidden(conn, "forbidden", "You don't have permission to manage API credentials.")

      {:error, :sudo_mode_required} ->
        forbidden(conn, "sudo_mode_required", "Sudo mode required. Please re-authenticate.")

      {:error, :invalid_uuid} ->
        {:error, :not_found}

      {:error, :not_found} ->
        {:error, :not_found}

      {:error, error} ->
        {:error, error}
    end
  end

  @doc """
  POST /api/v1/user/docs-search-credentials/:id/revoke
  """
  def revoke_docs_search(conn, %{"id" => id}) do
    scope = conn.assigns.current_scope

    with {:ok, refreshed_scope} <- RBAC.authorize_current(scope, [@api_credentials_permission]),
         :ok <- require_sudo(conn),
         {:ok, client_id} <- UserSessionAuth.cast_uuid(id),
         {:ok, %OAuthClient{} = client} <- find_own_docs_search_client(client_id, refreshed_scope),
         {:ok, revoked} <- Credentials.revoke_docs_search_client(client, scope: refreshed_scope) do
      json(conn, client_to_json(revoked))
    else
      {:error, :permission_revoked} ->
        forbidden(conn, "forbidden", "You don't have permission to manage API credentials.")

      {:error, :sudo_mode_required} ->
        forbidden(conn, "sudo_mode_required", "Sudo mode required. Please re-authenticate.")

      {:error, :invalid_uuid} ->
        {:error, :not_found}

      {:error, :not_found} ->
        {:error, :not_found}

      {:error, error} ->
        {:error, error}
    end
  end

  @doc """
  DELETE /api/v1/user/docs-search-credentials/:id
  """
  def delete_docs_search(conn, %{"id" => id}) do
    scope = conn.assigns.current_scope

    with {:ok, refreshed_scope} <- RBAC.authorize_current(scope, [@api_credentials_permission]),
         :ok <- require_sudo(conn),
         {:ok, client_id} <- UserSessionAuth.cast_uuid(id),
         {:ok, %OAuthClient{} = client} <- find_own_docs_search_client(client_id, refreshed_scope),
         :ok <-
           OAuthClient.destroy(client,
             actor: SystemActor.system(:docs_search_credentials_api)
           ) do
      json(conn, %{status: "deleted", id: client.id})
    else
      {:error, :permission_revoked} ->
        forbidden(conn, "forbidden", "You don't have permission to manage API credentials.")

      {:error, :sudo_mode_required} ->
        forbidden(conn, "sudo_mode_required", "Sudo mode required. Please re-authenticate.")

      {:error, :invalid_uuid} ->
        {:error, :not_found}

      {:error, :not_found} ->
        {:error, :not_found}

      {:error, error} ->
        {:error, error}
    end
  end

  defp require_sudo(conn) do
    if UserSessionAuth.sudo_authenticated?(conn), do: :ok, else: {:error, :sudo_mode_required}
  end

  # Strict self-only: even an admin calling `/api/v1/user/api-credentials/:id`
  # may only act on their own unbound personal clients.
  defp find_own_personal_client(client_id, user) do
    case OAuthClient.get_by_id(client_id, actor: user, not_found_error?: false) do
      {:ok, %OAuthClient{user_id: user_id, web_property_id: nil, scopes: scopes} = client} ->
        if user_id == user.id and OAuthClient.docs_search_scope() not in (scopes || []) do
          {:ok, client}
        else
          {:error, :not_found}
        end

      {:ok, nil} ->
        {:error, :not_found}

      {:error, %Ash.Error.Forbidden{}} ->
        {:error, :not_found}

      {:error, error} ->
        {:error, error}
    end
  end

  defp find_own_docs_search_client(client_id, scope) do
    scope
    |> own_docs_search_query()
    |> Ash.Query.filter(id == ^client_id)
    |> Ash.read_one(scope: scope)
    |> case do
      {:ok, %OAuthClient{} = client} -> {:ok, client}
      {:ok, nil} -> {:error, :not_found}
      {:error, error} -> {:error, error}
    end
  end

  defp own_docs_search_query(scope) do
    user_id = scope.user.id

    OAuthClient
    |> Ash.Query.for_read(:docs_search_clients, %{}, scope: scope)
    |> Ash.Query.filter(user_id == ^user_id)
  end

  defp parse_name(name) when is_binary(name) do
    trimmed = String.trim(name)
    if trimmed == "", do: {:error, "name", "is required"}, else: {:ok, trimmed}
  end

  defp parse_name(_), do: {:error, "name", "is required"}

  defp parse_scopes(:error), do: {:ok, ["read"]}

  defp parse_scopes({:ok, scopes}) when is_list(scopes) do
    if Enum.all?(scopes, &(is_binary(&1) and String.trim(&1) != "")) do
      cleaned =
        scopes
        |> Enum.map(&String.trim/1)
        |> Enum.uniq()

      cond do
        cleaned == [] ->
          {:error, "scopes", "at least one scope is required"}

        Enum.all?(cleaned, &OauthScopes.valid_name?/1) ->
          {:ok, cleaned}

        true ->
          {:error, "scopes", "contains unsupported scope(s); allowed: #{Enum.join(OauthScopes.names(), ", ")}"}
      end
    else
      {:error, "scopes", "must be a list of non-empty strings"}
    end
  end

  defp parse_scopes({:ok, _}), do: {:error, "scopes", "must be a list of strings"}

  defp parse_description(nil), do: {:ok, nil}

  defp parse_description(value) when is_binary(value) do
    case String.trim(value) do
      "" -> {:ok, nil}
      trimmed -> {:ok, trimmed}
    end
  end

  defp parse_description(_), do: {:error, "description", "must be a string"}

  defp client_to_json(%OAuthClient{} = client) do
    %{
      id: client.id,
      name: client.name,
      description: client.description,
      secret_prefix: client.secret_prefix,
      secret_version: client.secret_version || 1,
      scopes: client.scopes || [],
      enabled: client.enabled == true,
      revoked_at: format_datetime(client.revoked_at),
      expires_at: format_datetime(client.expires_at),
      last_used_at: format_datetime(client.last_used_at),
      use_count: client.use_count || 0,
      status: client_status(client),
      inserted_at: format_datetime(client.inserted_at)
    }
  end

  defp client_status(%OAuthClient{} = client) do
    cond do
      not is_nil(client.revoked_at) -> "revoked"
      expired?(client.expires_at) -> "expired"
      client.enabled == false -> "disabled"
      true -> "active"
    end
  end

  defp expired?(%DateTime{} = exp), do: DateTime.compare(exp, DateTime.utc_now()) != :gt
  defp expired?(_), do: false

  defp format_datetime(value), do: UserSessionAuth.format_datetime(value)

  defp forbidden(conn, error, message) do
    conn
    |> put_status(:forbidden)
    |> json(%{error: error, message: message})
  end

  defp unprocessable(conn, field, message) do
    conn
    |> put_status(:unprocessable_entity)
    |> json(%{error: "validation_error", details: [%{field: field, message: message}]})
  end
end
