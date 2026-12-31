defmodule ServiceRadarWebNGWeb.UserAuth.Request do
  @moduledoc false
  import Plug.Conn
  import ServiceRadarWebNGWeb.UserAuth.Claims
  import ServiceRadarWebNGWeb.UserAuth.Session

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Auth.Guardian
  alias ServiceRadarWebNGWeb.Auth.ConfigCache
  alias ServiceRadarWebNGWeb.Plugs.ApiAuth
  alias ServiceRadarWebNGWeb.Plugs.RejectDocsSearchToken
  alias ServiceRadarWebNGWeb.Plugs.RejectRumSessionSummaryToken
  alias ServiceRadarWebNGWeb.Plugs.RequireConfigurationScope
  alias ServiceRadarWebNGWeb.StreamSignIn

  require Logger

  @user_token_key "user_token"
  @user_refresh_token_key "user_refresh_token"
  @api_path_prefixes [["api"], ["topology"]]
  # These POST endpoints only query or analyze caller-supplied data. Every
  # other POST through UserAuth requires a write or an explicit narrow grant.
  @read_only_api_post_paths [
    ["api", "query"],
    ["api", "admin", "topology", "route-analysis"],
    ["api", "mobile", "v1", "dashboards", "authored", :any, "panels", :any, "data"],
    ["api", "mobile", "v1", "dashboards", "package", :any, "panels", :any, "data"],
    ["api", "mobile", "v1", "dashboards", "package", :any, "panels", :any, "layers", :any, "data"]
  ]

  defp bearer_token(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> token] -> {:ok, String.trim(token)}
      ["bearer " <> token] -> {:ok, String.trim(token)}
      _ -> :error
    end
  end

  defp log_session_failure(conn, reason) do
    Logger.info("Session token rejected",
      reason: inspect(reason),
      path: conn.request_path,
      method: conn.method
    )
  end

  @doc """
  Authenticates the user by verifying the Guardian JWT token in the session.

  The token is stored under "user_token" key by `log_in_user/3`.
  """
  def fetch_current_scope_for_user(conn, _opts) do
    with %{halted: false} = conn <- RejectRumSessionSummaryToken.call(conn, []),
         %{halted: false} = conn <- RejectDocsSearchToken.call(conn, []) do
      assign_current_scope(conn)
    end
  end

  defp assign_current_scope(conn) do
    # If another plug (ex: gateway proxy auth) already established a user scope,
    # don't override it.
    case conn.assigns[:current_scope] do
      %Scope{user: user} when not is_nil(user) ->
        conn

      _ ->
        # In passive_proxy mode, an upstream gateway may inject an Authorization
        # header containing a non-Guardian JWT. Avoid treating that as a
        # ServiceRadar bearer token.
        if ConfigCache.passive_proxy?() do
          authenticate_from_session(conn)
        else
          authenticate_from_bearer_or_session(conn)
        end
    end
  end

  defp authenticate_from_session(conn) do
    token = get_session(conn, @user_token_key)

    if is_binary(token) do
      authenticate_with_token(conn, token, :session)
    else
      assign(conn, :current_scope, Scope.for_user(nil))
    end
  end

  defp authenticate_from_bearer_or_session(conn) do
    case bearer_token(conn) do
      {:ok, token} ->
        authenticate_with_token(conn, token, :bearer)

      :error ->
        authenticate_from_session(conn)
    end
  end

  defp authenticate_with_token(conn, token, :session) do
    case Guardian.verify_token(token, token_type: "access") do
      {:ok, user, claims} ->
        refresh_and_assign_scope(conn, user, claims)

      {:error, :token_expired} ->
        maybe_recover_expired_session(conn, token)

      {:error, reason} ->
        handle_session_failure(conn, reason)
    end
  end

  defp authenticate_with_token(conn, token, :bearer) do
    # OAuth2 client-credentials tokens are minted by `Guardian.create_api_token/2`
    # with `typ: "api"`, whereas browser sessions use `typ: "access"`. Verify
    # without pinning a token_type so both are accepted here — Guardian's
    # `@default_allowed_token_types` is `~w(access api)`, which still rejects
    # refresh tokens. Pinning `token_type: "access"` rejected every
    # OAuth-issued bearer token with `authentication_required`.
    case Guardian.verify_token(token) do
      {:ok, user, claims} ->
        conn =
          conn
          |> assign(:current_scope, create_scope(user, identity_claims: %{}))
          |> StreamSignIn.put_token(claims)

        if claims["typ"] == "api" do
          conn
          |> assign(:oauth_token_scope, ApiAuth.oauth_scope_string(claims))
          |> assign(:oauth_grant_id, claims["grant_id"])
          |> RequireConfigurationScope.call(
            path_prefixes: @api_path_prefixes,
            read_only_post_paths: @read_only_api_post_paths
          )
        else
          conn
        end

      {:error, reason} ->
        log_session_failure(conn, reason)
        assign(conn, :current_scope, Scope.for_user(nil))
    end
  end

  defp maybe_recover_expired_session(conn, expired_access_token) do
    with refresh_token when is_binary(refresh_token) and refresh_token != "" <-
           get_session(conn, @user_refresh_token_key),
         {:ok, user, refresh_claims} <-
           Guardian.verify_token(refresh_token, token_type: "refresh"),
         expired_claims = peek_token_claims(expired_access_token),
         true <- matching_session_subject?(expired_claims, refresh_claims) do
      refresh_and_assign_scope(conn, user, refresh_claims,
        force: true,
        last_active_claims: expired_claims
      )
    else
      nil ->
        handle_session_failure(conn, :token_expired)

      "" ->
        handle_session_failure(conn, :token_expired)

      false ->
        handle_session_failure(conn, :invalid_token)

      {:error, reason} ->
        handle_session_failure(conn, reason)
    end
  end

  defp refresh_and_assign_scope(conn, user, claims, opts \\ []) do
    case refresh_session(conn, user, claims, opts) do
      {:ok, refreshed_conn} ->
        refreshed_conn
        |> assign(:current_scope, create_scope(user, refreshed_conn))
        |> StreamSignIn.put_session(claims, get_session_identity_claims(refreshed_conn))

      {:error, refreshed_conn} ->
        assign(refreshed_conn, :current_scope, Scope.for_user(nil))
    end
  end

  # The session may still be good, so it stays for the next request.
  defp handle_session_failure(conn, :revocation_unavailable = reason) do
    log_session_failure(conn, reason)
    assign(conn, :current_scope, Scope.for_user(nil))
  end

  defp handle_session_failure(conn, reason) do
    log_session_failure(conn, reason)

    conn
    |> clear_session()
    |> configure_session(renew: true)
    |> assign(:current_scope, Scope.for_user(nil))
  end
end
