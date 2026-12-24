defmodule ServiceRadarWebNGWeb.OAuthController do
  @moduledoc """
  OAuth2 Token endpoint controller.

  Implements the OAuth2 Client Credentials grant flow for API access.

  ## Token Endpoint

  POST /oauth/token

  Accepts the following grant types:
  - `client_credentials` - Exchange client_id and client_secret for an access token
  - `authorization_code` - PKCE code exchange for a first-party client
  - `refresh_token` - Rotate a refresh token while the IdP session is live
  - `password` - Resource-owner password (not used by first-party clients)

  ## Request Format

  The examples use personal clients. For web property clients, omit `scope`
  or request only the scope defined by
  `ServiceRadar.Identity.OAuthClient.rum_session_summary_scope/0`. For
  docs-search clients, omit `scope` or request only
  `ServiceRadar.Identity.OAuthClient.docs_search_scope/0`.

  Content-Type: application/x-www-form-urlencoded

  ```
  grant_type=client_credentials
  &client_id=<uuid>
  &client_secret=<secret>
  &scope=read write (optional)
  ```

  Or using Basic Auth:

  ```
  Authorization: Basic <base64(client_id:client_secret)>
  grant_type=client_credentials
  &scope=read write (optional)
  ```

  ## Response Format

  Success (200):
  ```json
  {
    "access_token": "<jwt>",
    "token_type": "Bearer",
    "expires_in": 3600,
    "scope": "read write"
  }
  ```

  Error (400/401):
  ```json
  {
    "error": "invalid_client",
    "error_description": "Invalid client credentials"
  }
  ```
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.Constants
  alias ServiceRadar.Identity.OAuthClient
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Identity.User
  alias ServiceRadar.Security.AuthLockout
  alias ServiceRadar.Security.Lockouts
  alias ServiceRadar.Security.RateLimiter
  alias ServiceRadarWebNG.Audit.UserAuthEvents
  alias ServiceRadarWebNG.Auth.Guardian
  alias ServiceRadarWebNG.Mcp.OAuth
  alias ServiceRadarWebNGWeb.Auth.LoginPolicy
  alias ServiceRadarWebNGWeb.ClientIP
  alias ServiceRadarWebNGWeb.OAuth.CodeGrants
  alias ServiceRadarWebNGWeb.PasswordLogin
  alias ServiceRadarWebNGWeb.Plugs.RateLimit
  alias ServiceRadarWebNGWeb.SignInLimits

  require Logger

  # Default token TTL: 1 hour
  @default_ttl_seconds 3600
  @rum_session_summary_scope OAuthClient.rum_session_summary_scope()
  @docs_search_scope OAuthClient.docs_search_scope()
  # The `/token` endpoint is multiplexed by `grant_type`, so the limits are
  # taken here rather than in a pipeline. The password grant shares the limits
  # of the sign-in forms.

  @doc """
  OAuth2 token endpoint.

  Handles the token exchange for supported grant types.
  """
  def token(conn, %{"grant_type" => "client_credentials", "scope" => scope})
      when not is_nil(scope) and not is_binary(scope) do
    error_response(conn, 400, "invalid_scope", "scope must be a string")
  end

  def token(conn, params) do
    case params["grant_type"] do
      "client_credentials" ->
        handle_client_credentials(conn, params)

      "password" ->
        handle_password(conn, params)

      "authorization_code" ->
        CodeGrants.authorization_code(conn, params)

      "refresh_token" ->
        CodeGrants.refresh_token(conn, params)

      nil ->
        error_response(conn, 400, "invalid_request", "Missing grant_type parameter")

      grant_type ->
        error_response(
          conn,
          400,
          "unsupported_grant_type",
          "Grant type '#{grant_type}' is not supported"
        )
    end
  end

  defp handle_password(conn, params) do
    username = params["username"]
    password = params["password"]

    cond do
      not (is_binary(username) and is_binary(password)) ->
        error_response(conn, 400, "invalid_request", "Missing username or password")

      from_another_site?(conn) ->
        error_response(conn, 400, "invalid_request", "The password grant is not available to other web sites")

      true ->
        case RateLimit.take(conn, SignInLimits.password(conn, username)) do
          {:ok, conn} -> do_handle_password(conn, params, username, password)
          {:error, retry_after} -> rate_limited_response(conn, retry_after)
        end
    end
  end

  # This route has no CSRF token, so any web page can make its visitors' browsers
  # send wrong passwords and use up the limits of their address. A browser names
  # the page's origin on every such POST; other clients send none.
  defp from_another_site?(conn) do
    case get_req_header(conn, "origin") do
      [] -> false
      [origin | _] -> URI.parse(origin).host != conn.host
    end
  end

  defp do_handle_password(conn, params, username, password) do
    scopes = parse_scopes(params["scope"] || "read write")
    break_glass? = LoginPolicy.force_local_login?()

    with nil <- Lockouts.active_lockout(username),
         {:ok, user} <- PasswordLogin.verify(conn, username, password, "oauth_password_grant"),
         {:ok, token, _full_claims} <-
           Guardian.create_api_token(user,
             scopes: Enum.map(scopes, &scope_to_atom/1),
             claims: Map.put(Guardian.password_claims(), "scope", Enum.join(scopes, " ")),
             ttl: {@default_ttl_seconds, :second}
           ),
         :ok <- PasswordLogin.confirm(user) do
      user_agent = conn |> get_req_header("user-agent") |> List.first()
      _ = UserAuthEvents.record_password_login(user, :oauth_password_grant, ClientIP.get(conn), user_agent, break_glass?)

      conn
      |> put_resp_content_type("application/json")
      |> put_resp_header("cache-control", "no-store")
      |> put_resp_header("pragma", "no-cache")
      |> send_resp(
        200,
        Jason.encode!(%{
          access_token: token,
          token_type: "Bearer",
          expires_in: @default_ttl_seconds,
          scope: Enum.join(scopes, " ")
        })
      )
    else
      %AuthLockout{} ->
        Logger.warning("OAuth password grant against locked account: #{username}")
        error_response(conn, 423, "account_locked", "Account temporarily locked")

      {:error, reason} when reason in [:invalid_credentials, :password_changed] ->
        error_response(conn, 401, "invalid_grant", "Invalid username or password")

      {:error, reason} ->
        Logger.error("Failed to create password grant token: #{inspect(reason)}")
        error_response(conn, 500, "server_error", "Failed to generate access token")
    end
  end

  defp handle_client_credentials(conn, params) do
    client_ip = get_client_ip(conn)

    case RateLimiter.check_and_record(:oauth_client_credentials, client_ip) do
      {:error, retry_after} ->
        rate_limited_response(conn, retry_after)

      :ok ->
        # Extract credentials from Basic Auth header or request body
        case extract_credentials(conn, params) do
          {:ok, client_id, client_secret} ->
            authenticate_client(conn, client_id, client_secret, params)

          {:error, reason} ->
            error_response(conn, 401, "invalid_client", reason)
        end
    end
  end

  defp extract_credentials(conn, params) do
    # First try Basic Auth header
    case get_basic_auth(conn) do
      {:ok, client_id, client_secret} ->
        {:ok, client_id, client_secret}

      :not_found ->
        # Fall back to request body
        client_id = params["client_id"]
        client_secret = params["client_secret"]

        if client_id && client_secret do
          {:ok, client_id, client_secret}
        else
          {:error, "Missing client credentials"}
        end
    end
  end

  defp get_basic_auth(conn) do
    with ["Basic " <> encoded] <- get_req_header(conn, "authorization"),
         {:ok, decoded} <- Base.decode64(encoded),
         [client_id, client_secret] <- String.split(decoded, ":", parts: 2) do
      {:ok, client_id, client_secret}
    else
      _ -> :not_found
    end
  end

  defp authenticate_client(conn, client_id, client_secret, params) do
    actor = SystemActor.system(:oauth_token)

    # Validate the client_id is a valid UUID
    case Ecto.UUID.cast(client_id) do
      {:ok, uuid} ->
        # Authenticate using the OAuthClient resource.
        # Pass the system actor so the read is authorized (the `:authenticate`
        # bypass runs with a nil actor otherwise); previously `actor` was only
        # used below for record_use, so valid credentials were rejected.
        case OAuthClient.authenticate(uuid, client_secret, actor: actor) do
          {:ok, %OAuthClient{web_property_id: web_property_id} = client}
          when is_binary(web_property_id) ->
            issue_web_property_client_token(conn, client, params, actor)

          {:ok, %OAuthClient{web_property_id: nil, scopes: [@docs_search_scope]} = client} ->
            issue_docs_search_client_token(conn, client, params, actor)

          {:ok, client} ->
            if @rum_session_summary_scope in client.scopes or @docs_search_scope in client.scopes do
              error_response(conn, 403, "unauthorized_client", "Client scope configuration is invalid")
            else
              # Validate and filter requested scopes
              requested_scopes = parse_scopes(params["scope"])
              granted_scopes = validate_scopes(requested_scopes, client.scopes)

              if not OAuth.client_credentials_enabled?() and Enum.member?(granted_scopes, "mcp") do
                error_response(
                  conn,
                  400,
                  "unauthorized_client",
                  "MCP client credentials are disabled"
                )
              else
                ip = get_client_ip(conn)
                OAuthClient.record_use(client, %{last_used_ip: ip}, actor: actor)
                issue_token(conn, client, granted_scopes)
              end
            end

          {:error, _} ->
            Logger.warning("OAuth client authentication failed for client_id: #{client_id}")
            error_response(conn, 401, "invalid_client", "Invalid client credentials")
        end

      :error ->
        error_response(conn, 401, "invalid_client", "Invalid client_id format")
    end
  end

  defp parse_scopes(nil), do: []
  defp parse_scopes(scope) when is_binary(scope), do: String.split(scope, ~r/[\s,]+/, trim: true)

  defp validate_scopes([], client_scopes), do: client_scopes

  defp validate_scopes(requested, client_scopes) do
    # Only grant scopes that the client has
    Enum.filter(requested, &(&1 in client_scopes))
  end

  defp scope_to_atom(scope), do: ServiceRadarWebNG.Api.OauthScopes.to_atom(scope)

  defp issue_web_property_client_token(conn, client, params, actor) do
    rum_scope = OAuthClient.rum_session_summary_scope()
    requested_scopes = parse_scopes(params["scope"])

    cond do
      client.scopes != [rum_scope] ->
        error_response(conn, 403, "unauthorized_client", "Client scope configuration is invalid")

      requested_scopes != [] and requested_scopes != [rum_scope] ->
        error_response(conn, 400, "invalid_scope", "Requested scope is not permitted for this client")

      true ->
        ip = get_client_ip(conn)
        OAuthClient.record_use(client, %{last_used_ip: ip}, actor: actor)

        case Guardian.create_rum_session_summary_token(client, ttl: {@default_ttl_seconds, :second}) do
          {:ok, token, _full_claims} ->
            conn
            |> put_resp_content_type("application/json")
            |> put_resp_header("cache-control", "no-store")
            |> put_resp_header("pragma", "no-cache")
            |> send_resp(
              200,
              Jason.encode!(%{
                access_token: token,
                token_type: "Bearer",
                expires_in: @default_ttl_seconds,
                scope: rum_scope
              })
            )

          {:error, reason} ->
            Logger.error("Failed to create RUM session summary token: #{inspect(reason)}")
            error_response(conn, 500, "server_error", "Failed to generate access token")
        end
    end
  end

  defp issue_docs_search_client_token(conn, client, params, actor) do
    docs_scope = @docs_search_scope
    requested_scopes = parse_scopes(params["scope"])

    cond do
      client.scopes != [docs_scope] or not is_nil(client.web_property_id) ->
        error_response(conn, 403, "unauthorized_client", "Client scope configuration is invalid")

      requested_scopes != [] and requested_scopes != [docs_scope] ->
        error_response(conn, 400, "invalid_scope", "Requested scope is not permitted for this client")

      true ->
        ip = get_client_ip(conn)
        OAuthClient.record_use(client, %{last_used_ip: ip}, actor: actor)

        case Guardian.create_docs_search_token(client, ttl: {@default_ttl_seconds, :second}) do
          {:ok, token, _full_claims} ->
            conn
            |> put_resp_content_type("application/json")
            |> put_resp_header("cache-control", "no-store")
            |> put_resp_header("pragma", "no-cache")
            |> send_resp(
              200,
              Jason.encode!(%{
                access_token: token,
                token_type: "Bearer",
                expires_in: @default_ttl_seconds,
                scope: docs_scope
              })
            )

          {:error, reason} ->
            Logger.error("Failed to create docs search token: #{inspect(reason)}")
            error_response(conn, 500, "server_error", "Failed to generate access token")
        end
    end
  end

  defp issue_token(conn, client, scopes) do
    # Load the user for the token
    actor = SystemActor.system(:oauth_token)

    case User.get_by_id(client.user_id, actor: actor) do
      {:ok, user} ->
        scopes = permitted_scopes(user, scopes)

        if scopes == [] do
          error_response(
            conn,
            403,
            "unauthorized_client",
            "No permitted scopes for this account"
          )
        else
          issue_token_for_user(conn, client, user, scopes)
        end

      {:error, _} ->
        Logger.error("OAuth client #{client.id} has invalid user_id #{client.user_id}")
        error_response(conn, 500, "server_error", "Client configuration error")
    end
  end

  defp issue_token_for_user(conn, client, user, scopes) do
    extra_claims = %{
      "client_id" => to_string(client.id),
      "scope" => Enum.join(scopes, " ")
    }

    case Guardian.create_api_token(user,
           scopes: Enum.map(scopes, &scope_to_atom/1),
           claims: extra_claims,
           ttl: {@default_ttl_seconds, :second}
         ) do
      {:ok, token, _full_claims} ->
        conn
        |> put_resp_content_type("application/json")
        |> put_resp_header("cache-control", "no-store")
        |> put_resp_header("pragma", "no-cache")
        |> send_resp(
          200,
          Jason.encode!(%{
            access_token: token,
            token_type: "Bearer",
            expires_in: @default_ttl_seconds,
            scope: Enum.join(scopes, " ")
          })
        )

      {:error, reason} ->
        Logger.error("Failed to create access token: #{inspect(reason)}")
        error_response(conn, 500, "server_error", "Failed to generate access token")
    end
  end

  defp permitted_scopes(user, scopes) do
    if RBAC.has_permission?(user, Constants.mcp_manage_permission()) do
      scopes
    else
      List.delete(scopes, "mcp")
    end
  end

  defp get_client_ip(conn) do
    ClientIP.get(conn)
  end

  defp error_response(conn, status, error, description) do
    conn
    |> put_resp_content_type("application/json")
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_header("pragma", "no-cache")
    |> send_resp(
      status,
      Jason.encode!(%{
        error: error,
        error_description: description
      })
    )
  end

  defp rate_limited_response(conn, retry_after) do
    conn
    |> put_resp_header("retry-after", to_string(retry_after))
    |> error_response(
      429,
      "slow_down",
      "Too many authentication attempts. Please try again later."
    )
  end
end
