defmodule ServiceRadarWebNGWeb.UserAuth do
  @moduledoc """
  Authentication helpers using Guardian JWT tokens.

  Handles session management, current user loading, and LiveView authentication
  using Guardian JWT tokens stored in the session.

  This is a single-deployment UI. Schema context is implicit from the database
  connection's search_path, so we only need to track the authenticated user.
  """

  use ServiceRadarWebNGWeb, :verified_routes

  import Phoenix.Controller
  import Plug.Conn

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Auth.Guardian
  alias ServiceRadarWebNG.Auth.TokenRevocation
  alias ServiceRadarWebNG.Homepage
  alias ServiceRadarWebNG.OAuth.IdP
  alias ServiceRadarWebNGWeb.Auth.ConfigCache
  alias ServiceRadarWebNGWeb.Auth.LoginPolicy
  alias ServiceRadarWebNGWeb.Plugs.ApiAuth
  alias ServiceRadarWebNGWeb.Plugs.RejectDocsSearchToken
  alias ServiceRadarWebNGWeb.Plugs.RejectRumSessionSummaryToken
  alias ServiceRadarWebNGWeb.Plugs.RequireConfigurationScope
  alias ServiceRadarWebNGWeb.StreamSignIn

  require Logger

  @default_idle_timeout_seconds 60 * 60
  @default_refresh_threshold_seconds 45 * 60
  @activity_touch_interval_seconds 60
  @session_started_key :session_started_at
  @last_active_key "session_last_active_at"
  @user_token_key "user_token"
  @user_refresh_token_key "user_refresh_token"
  @identity_claims_key "identity_claims"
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
  @sudo_at_key "sudo_authenticated_at"
  # The permission that guards role profiles, so only full administrators hold it.
  @dev_tools_permission "settings.rbac.manage"
  @sensitive_identity_claim_keys ~w[
    access_token
    assertion
    client_secret
    credential
    id_token
    password
    passphrase
    private_key
    refresh_token
    secret
    token
  ]

  @doc """
  Logs the user in by creating a Guardian session token.

  Stores the token in the session and sets up the live socket ID for
  broadcasting disconnects on logout.

  `:confirm` in `params` is a function that is asked once the tokens exist. The
  session starts only if it still answers `:ok`.
  """
  def log_in_user(conn, user, params \\ %{}) do
    return_to = sanitize_return_path(get_session(conn, :user_return_to) || params["return_to"])

    case put_user_session(conn, user, params) do
      {:ok, conn} ->
        redirect_after_log_in(conn, user, params, return_to)

      {:error, _reason} ->
        conn
        |> clear_flash()
        |> put_flash(:error, "Unable to complete sign-in. Please try again.")
        |> redirect(to: ~p"/users/log-in")
    end
  end

  # A deep link always wins; otherwise the configured homepage does
  # (add-configurable-default-homepage, D2). The homepage is resolved with the
  # signing-in user's own scope, so a dashboard they cannot open is skipped.
  defp redirect_after_log_in(conn, _user, _params, return_to) when is_binary(return_to) do
    redirect(conn, to: return_to)
  end

  defp redirect_after_log_in(conn, user, params, nil) do
    landing = Homepage.resolve(create_scope(user, identity_claims: params_identity_claims(params)))

    conn
    |> maybe_flash_unavailable_homepage(landing)
    |> redirect(to: landing.path)
  end

  defp maybe_flash_unavailable_homepage(conn, %{user_homepage_unavailable?: true}) do
    put_flash(conn, :info, "Your homepage dashboard is no longer available; showing the default.")
  end

  defp maybe_flash_unavailable_homepage(conn, _landing), do: conn

  @doc """
  Establishes a Guardian-backed browser session without redirecting.

  Gateway proxy authentication uses this after validating the upstream JWT so
  Phoenix LiveView navigation can authenticate from the normal session token.
  """
  def put_user_session(conn, user, params \\ %{}) do
    session_started_at = System.system_time(:second)
    max_age_seconds = Guardian.session_absolute_timeout_seconds()
    claims = token_claims(params_identity_claims(params))

    with {:ok, token, _claims} <- Guardian.create_access_token(user, claims: claims),
         {:ok, refresh_token, _refresh_claims} <- Guardian.create_refresh_token(user, claims: claims),
         :ok <- Map.get(params, :confirm, fn -> :ok end).() do
      {:ok,
       conn
       |> put_session(@user_token_key, token)
       |> put_session(@user_refresh_token_key, refresh_token)
       |> put_session(@session_started_key, session_started_at)
       |> put_session(@last_active_key, session_started_at)
       |> put_session(@sudo_at_key, session_started_at)
       |> put_identity_claims_session(params)
       |> put_mcp_idp_refresh_session(params)
       |> delete_session(:user_return_to)
       |> delete_session("oauth_login_hint")
       |> put_session(:live_socket_id, "users_sessions:#{user.id}")
       |> configure_session(renew: true, max_age: max_age_seconds)
       |> assign(:current_user, user)}
    end
  end

  @doc """
  Builds the same authenticated scope used by session-backed requests.
  """
  def scope_for_user(user, opts \\ []), do: create_scope(user, opts)

  @doc """
  Sanitizes identity claims before placing them in session or socket scope.
  """
  def sanitize_identity_claims(claims), do: normalize_identity_claims(claims)

  @doc """
  Logs the user out.

  Revokes the JWT token, clears the session, and broadcasts disconnect to LiveViews.
  """
  def log_out_user(conn) do
    case conn.assigns |> Map.get(:current_scope) |> then(&(&1 && &1.user)) do
      nil ->
        :ok

      user ->
        _ =
          ServiceRadarWebNG.Audit.UserAuthEvents.record_logout(conn, user, user.last_auth_method)

        :ok
    end

    # Revoke the JWT token to prevent reuse
    revoke_current_token(conn)

    if live_socket_id = get_session(conn, :live_socket_id) do
      ServiceRadarWebNGWeb.Endpoint.broadcast(live_socket_id, "disconnect", %{})
    end

    conn
    |> clear_session()
    |> configure_session(renew: true)
    |> redirect(to: ~p"/")
  end

  defp revoke_current_token(conn) do
    revoke_session_token(get_session(conn, @user_token_key), [])
    revoke_session_token(get_session(conn, @user_refresh_token_key), token_type: "refresh")
    :ok
  end

  defp revoke_session_token(token, opts) when is_binary(token) and token != "" do
    _ = Guardian.revoke_token(token, Keyword.put_new(opts, :reason, :user_logout))
    :ok
  end

  defp revoke_session_token(_token, _opts), do: :ok

  @doc """
  Refreshes the active browser session cookie during an explicit keepalive request.

  Enforces both `idle_timeout_seconds` and `absolute_timeout_seconds` before
  issuing a fresh access token and advancing `session_last_active_at`.
  """
  def keepalive_session(conn) do
    case conn.assigns[:current_scope] do
      %Scope{user: user} = scope when not is_nil(user) ->
        claims = peek_session_claims(conn)

        case refresh_session(conn, user, claims, force: true) do
          {:ok, refreshed_conn} ->
            updated_scope = %{scope | identity_claims: get_session_identity_claims(refreshed_conn)}
            {:ok, assign(refreshed_conn, :current_scope, updated_scope)}

          {:error, refreshed_conn} ->
            {:error, assign(refreshed_conn, :current_scope, Scope.for_user(nil))}
        end

      _ ->
        {:error, conn}
    end
  end

  defp refresh_session(conn, user, claims, opts) do
    {conn, session_started_at} = ensure_session_started_at(conn, claims)
    {conn, last_active_at} = ensure_last_active_at(conn, claims, opts)
    now = System.system_time(:second)
    idle_timeout_seconds = session_idle_timeout_seconds()
    absolute_timeout_seconds = Guardian.session_absolute_timeout_seconds()

    cond do
      now - session_started_at >= absolute_timeout_seconds ->
        log_session_expired(conn, user, session_started_at, absolute_timeout_seconds)
        {:error, clear_expired_session(conn)}

      now - last_active_at >= idle_timeout_seconds ->
        log_session_idle_expired(conn, user, last_active_at, idle_timeout_seconds)
        {:error, clear_expired_session(conn)}

      true ->
        continue_session(conn, user, claims, %{
          now: now,
          remaining_absolute_seconds: max(absolute_timeout_seconds - (now - session_started_at), 1),
          last_active_at: last_active_at,
          idle_timeout_seconds: idle_timeout_seconds,
          force_refresh?: Keyword.get(opts, :force, false)
        })
    end
  end

  # A session made with a password goes on only while the account may still sign in
  # with one. That is asked on every request, not only when the token is renewed:
  # the browser keeps the cookie, so clearing it ends no copy of the session.
  # Settings that cannot be read end nothing and issue nothing.
  defp continue_session(conn, user, claims, refresh) do
    case session_rule(get_session(conn, @identity_claims_key), user) do
      :allow ->
        apply_sliding_refresh(conn, user, claims, refresh)

      :deny ->
        Logger.info("Session ended because its account must sign in with SSO", user_id: user.id)
        {:error, clear_expired_session(conn)}

      :undecided ->
        keep_unrenewed(conn, refresh.now)
    end
  end

  # What the session still holds is good, but nothing new can be issued now.
  defp keep_unrenewed(conn, now) do
    if access_token_remaining_seconds(peek_session_claims(conn), now) > 0, do: {:ok, conn}, else: {:error, conn}
  end

  defp apply_sliding_refresh(conn, user, claims, %{
         now: now,
         remaining_absolute_seconds: remaining_absolute_seconds,
         last_active_at: last_active_at,
         idle_timeout_seconds: idle_timeout_seconds,
         force_refresh?: force_refresh?
       }) do
    remaining_access_ttl = access_token_remaining_seconds(claims, now)
    threshold = session_refresh_threshold_seconds(idle_timeout_seconds)

    cond do
      force_refresh? or remaining_access_ttl < threshold ->
        mint_access_token_in_session(conn, user, claims, now, remaining_absolute_seconds)

      now - last_active_at >= @activity_touch_interval_seconds ->
        refreshed_conn =
          conn
          |> put_session(@last_active_key, now)
          |> configure_session(max_age: remaining_absolute_seconds)

        {:ok, refreshed_conn}

      true ->
        {:ok, conn}
    end
  end

  @doc """
  Whether a session with these identity claims may still be used.

  A session made with a password may not once its account has to sign in with SSO.
  Settings that cannot be read end no session.
  """
  @spec session_permitted?(map() | nil, map()) :: boolean()
  def session_permitted?(identity_claims, user), do: session_rule(identity_claims, user) != :deny

  defp session_rule(identity_claims, user) do
    if from_password?(normalize_identity_claims(identity_claims)), do: LoginPolicy.decide(user), else: :allow
  end

  defp token_claims(identity_claims), do: if(from_password?(identity_claims), do: Guardian.password_claims(), else: %{})

  defp from_password?(identity_claims), do: IdP.auth_method(identity_claims) == :password

  # The new token is newer than anything that ended the user's sign-ins since
  # `claims` were checked, so the time of the token being renewed is checked again.
  defp mint_access_token_in_session(conn, user, claims, now, remaining_absolute_seconds) do
    token_claims = token_claims(get_session_identity_claims(conn))

    with {:ok, token, _claims} <- Guardian.create_access_token(user, claims: token_claims),
         :ok <- TokenRevocation.check_user_revoked(user.id, claims["iat"]) do
      refreshed_conn =
        conn
        |> put_session(@user_token_key, token)
        |> put_session(@last_active_key, now)
        |> configure_session(max_age: remaining_absolute_seconds)

      {:ok, refreshed_conn}
    else
      {:error, :revocation_unavailable} ->
        keep_unrenewed(conn, now)

      {:error, reason} ->
        Logger.warning("Failed to refresh session token",
          reason: inspect(reason),
          user_id: user.id
        )

        {:error, clear_expired_session(conn)}
    end
  end

  defp clear_expired_session(conn) do
    conn
    |> clear_session()
    |> configure_session(renew: true)
  end

  defp ensure_session_started_at(conn, claims) do
    case parse_session_timestamp(get_session(conn, @session_started_key)) do
      {:ok, started_at, :stored} ->
        {conn, started_at}

      {:ok, started_at, :parsed} ->
        {put_session(conn, @session_started_key, started_at), started_at}

      :missing ->
        started_at = claim_issued_at(claims)
        {put_session(conn, @session_started_key, started_at), started_at}
    end
  end

  defp ensure_last_active_at(conn, claims, opts) do
    case parse_session_timestamp(get_session(conn, @last_active_key)) do
      {:ok, last_active_at, :stored} ->
        {conn, last_active_at}

      {:ok, last_active_at, :parsed} ->
        {put_session(conn, @last_active_key, last_active_at), last_active_at}

      :missing ->
        fallback_claims = Keyword.get(opts, :last_active_claims, claims)
        last_active_at = claim_issued_at(fallback_claims)
        {put_session(conn, @last_active_key, last_active_at), last_active_at}
    end
  end

  defp parse_session_timestamp(value) when is_integer(value), do: {:ok, value, :stored}

  defp parse_session_timestamp(value) when is_binary(value) do
    case Integer.parse(value) do
      {parsed, ""} -> {:ok, parsed, :parsed}
      _ -> :missing
    end
  end

  defp parse_session_timestamp(_value), do: :missing

  defp access_token_remaining_seconds(claims, now) do
    case Map.get(claims, "exp") do
      exp when is_integer(exp) -> exp - now
      exp when is_float(exp) -> trunc(exp) - now
      _ -> 0
    end
  end

  defp peek_session_claims(conn) do
    case get_session(conn, @user_token_key) do
      token when is_binary(token) and token != "" -> peek_token_claims(token)
      _ -> %{}
    end
  end

  defp peek_token_claims(token) when is_binary(token) do
    case Guardian.peek(token) do
      %{claims: claims} when is_map(claims) -> claims
      _ -> %{}
    end
  end

  defp peek_token_claims(_token), do: %{}

  defp claim_issued_at(claims) do
    case Map.get(claims, "iat") do
      iat when is_integer(iat) ->
        iat

      iat when is_float(iat) ->
        trunc(iat)

      iat when is_binary(iat) ->
        case Integer.parse(iat) do
          {parsed, ""} -> parsed
          _ -> System.system_time(:second)
        end

      _ ->
        System.system_time(:second)
    end
  end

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

  defp log_session_expired(conn, user, session_started_at, absolute_timeout_seconds) do
    Logger.info("Session expired due to absolute timeout",
      user_id: user.id,
      session_started_at: session_started_at,
      absolute_timeout_seconds: absolute_timeout_seconds,
      path: conn.request_path,
      method: conn.method
    )
  end

  defp log_session_idle_expired(conn, user, last_active_at, idle_timeout_seconds) do
    Logger.info("Session expired due to idle timeout",
      user_id: user.id,
      last_active_at: last_active_at,
      idle_timeout_seconds: idle_timeout_seconds,
      path: conn.request_path,
      method: conn.method
    )
  end

  defp session_config do
    Application.get_env(:serviceradar_web_ng, :session, [])
  end

  defp session_idle_timeout_seconds do
    Keyword.get(session_config(), :idle_timeout_seconds, @default_idle_timeout_seconds)
  end

  defp session_refresh_threshold_seconds(idle_timeout_seconds) do
    default_threshold =
      min(@default_refresh_threshold_seconds, max(div(idle_timeout_seconds * 3, 4), 1))

    session_config()
    |> Keyword.get(:refresh_threshold_seconds, default_threshold)
    |> min(idle_timeout_seconds)
    |> max(1)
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

  defp matching_session_subject?(%{"sub" => access_sub}, %{"sub" => refresh_sub})
       when is_binary(access_sub) and is_binary(refresh_sub) do
    Plug.Crypto.secure_compare(access_sub, refresh_sub)
  end

  defp matching_session_subject?(%{} = expired_claims, _refresh_claims) when map_size(expired_claims) == 0, do: true

  defp matching_session_subject?(_expired_claims, _refresh_claims), do: false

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

  @doc """
  Disconnects existing sockets for the given user IDs.
  """
  def disconnect_sessions(user_ids) when is_list(user_ids) do
    Enum.each(user_ids, fn user_id ->
      ServiceRadarWebNGWeb.Endpoint.broadcast("users_sessions:#{user_id}", "disconnect", %{})
    end)
  end

  @doc """
  Handles mounting and authenticating the current_scope in LiveViews.

  ## `on_mount` arguments

    * `:mount_current_scope` - Assigns current_scope
      to socket assigns based on the Guardian JWT token, or nil if
      there's no token or no matching user.

    * `:require_authenticated` - Authenticates the user from the session,
      and assigns the current_scope to socket assigns based
      on the Guardian JWT token.
      Redirects to login page if there's no logged user.

    * `:require_dev_tools_access` - Applies the rules of
      `require_dev_tools_access/2` at mount. A websocket mount does not run
      the router pipeline, so the developer LiveViews need both.

  ## Examples

  Use the `on_mount` lifecycle macro in LiveViews to mount or authenticate
  the `current_scope`:

      defmodule ServiceRadarWebNGWeb.PageLive do
        use ServiceRadarWebNGWeb, :live_view

        on_mount {ServiceRadarWebNGWeb.UserAuth, :mount_current_scope}
        ...
      end

  Or use the `live_session` of your router to invoke the on_mount callback:

      live_session :authenticated, on_mount: [{ServiceRadarWebNGWeb.UserAuth, :require_authenticated}] do
        live "/profile", ProfileLive, :index
      end
  """
  def on_mount(:mount_current_scope, _params, session, socket) do
    {:cont, mount_current_scope(socket, session)}
  end

  def on_mount(:require_authenticated, _params, session, socket) do
    socket = mount_current_scope(socket, session)

    if socket.assigns.current_scope && socket.assigns.current_scope.user do
      {:cont, socket}
    else
      socket =
        socket
        |> Phoenix.LiveView.put_flash(:error, "You must log in to access this page.")
        |> Phoenix.LiveView.redirect(to: ~p"/users/log-in")

      {:halt, socket}
    end
  end

  def on_mount(:require_sudo_mode, _params, session, socket) do
    with token when is_binary(token) <- session[@user_token_key],
         {:ok, user, _claims} <- Guardian.verify_token(token, token_type: "access"),
         true <- session_permitted?(session[@identity_claims_key], user) do
      check_sudo_mode(socket, session, user)
    else
      _ -> {:halt, Phoenix.LiveView.redirect(socket, to: ~p"/users/log-in")}
    end
  end

  def on_mount(:require_dev_tools_access, _params, session, socket) do
    socket = mount_current_scope(socket, session)

    case dev_tools_access(socket.assigns.current_scope) do
      :ok ->
        {:cont, socket}

      :disabled ->
        {:halt, Phoenix.LiveView.redirect(socket, to: ~p"/dashboard")}

      :unauthenticated ->
        {:halt,
         socket
         |> Phoenix.LiveView.put_flash(:error, "You must log in to access this page.")
         |> Phoenix.LiveView.redirect(to: ~p"/users/log-in")}

      :forbidden ->
        {:halt,
         socket
         |> Phoenix.LiveView.put_flash(:error, "You don't have permission to access this page.")
         |> Phoenix.LiveView.redirect(to: ~p"/dashboard")}
    end
  end

  defp check_sudo_mode(socket, session, user) do
    sudo_at_unix = session[@sudo_at_key]

    if sudo_at_unix &&
         ServiceRadarWebNG.Accounts.sudo_mode?(user, DateTime.from_unix!(sudo_at_unix)) do
      {:cont, socket}
    else
      socket =
        socket
        |> Phoenix.LiveView.put_flash(
          :error,
          "Session expired. Please sign in again to access account settings."
        )
        |> Phoenix.LiveView.redirect(to: ~p"/users/log-in")

      {:halt, socket}
    end
  end

  @doc """
  Sets the sudo authentication timestamp in the session.
  """
  def put_sudo_mode(conn) do
    put_session(conn, @sudo_at_key, DateTime.to_unix(DateTime.utc_now()))
  end

  @doc """
  Clears the sudo authentication timestamp from the session.
  """
  def delete_sudo_mode(conn) do
    delete_session(conn, @sudo_at_key)
  end

  defp mount_current_scope(socket, session) do
    Phoenix.Component.assign_new(socket, :current_scope, fn ->
      {user, identity_claims} =
        case verify_live_session_user(session) do
          {:ok, user} ->
            {user, normalize_identity_claims(session[@identity_claims_key])}

          :error ->
            {nil, %{}}
        end

      create_scope(user, identity_claims: identity_claims)
    end)
  end

  defp verify_live_session_user(session) do
    case session[@user_token_key] do
      token when is_binary(token) ->
        case Guardian.verify_token(token, token_type: "access") do
          {:ok, user, claims} ->
            if live_session_within_timeouts?(session, claims, claims) and
                 session_permitted?(session[@identity_claims_key], user) do
              {:ok, user}
            else
              :error
            end

          {:error, :token_expired} ->
            verify_live_refresh_user(session, token)

          {:error, _reason} ->
            :error
        end

      _ ->
        :error
    end
  end

  defp verify_live_refresh_user(session, expired_access_token) do
    with refresh_token when is_binary(refresh_token) and refresh_token != "" <-
           session[@user_refresh_token_key],
         {:ok, user, refresh_claims} <- Guardian.verify_token(refresh_token, token_type: "refresh"),
         expired_claims = peek_token_claims(expired_access_token),
         true <- matching_session_subject?(expired_claims, refresh_claims),
         true <- live_session_within_timeouts?(session, refresh_claims, expired_claims),
         :allow <- session_rule(session[@identity_claims_key], user) do
      {:ok, user}
    else
      _ -> :error
    end
  end

  defp live_session_within_timeouts?(session, started_claims, last_active_claims) do
    now = System.system_time(:second)
    idle_timeout_seconds = session_idle_timeout_seconds()
    absolute_timeout_seconds = Guardian.session_absolute_timeout_seconds()

    session_started_at =
      live_session_timestamp(
        session["session_started_at"] || session[:session_started_at],
        started_claims
      )

    last_active_at =
      live_session_timestamp(
        session[@last_active_key],
        last_active_claims
      )

    now - session_started_at < absolute_timeout_seconds and
      now - last_active_at < idle_timeout_seconds
  end

  defp live_session_timestamp(value, fallback_claims) do
    case parse_session_timestamp(value) do
      {:ok, ts, _} -> ts
      :missing -> claim_issued_at(fallback_claims)
    end
  end

  defp create_scope(nil, _opts), do: Scope.for_user(nil)

  defp create_scope(user, %Plug.Conn{} = conn) do
    create_scope(user, identity_claims: get_session_identity_claims(conn))
  end

  defp create_scope(user, opts) do
    permissions = ServiceRadar.Identity.RBAC.permissions_for_user(user)
    Scope.for_user(user, permissions: permissions, identity_claims: Keyword.get(opts, :identity_claims, %{}))
  end

  defp put_identity_claims_session(conn, params) do
    case params_identity_claims(params) do
      claims when map_size(claims) > 0 -> put_session(conn, @identity_claims_key, claims)
      _ -> delete_session(conn, @identity_claims_key)
    end
  end

  defp params_identity_claims(params) when is_map(params) do
    params
    |> Map.get("identity_claims", Map.get(params, :identity_claims, %{}))
    |> normalize_identity_claims()
  end

  defp params_identity_claims(_params), do: %{}

  defp put_mcp_idp_refresh_session(conn, params) do
    IdP.put_login_token(conn, Map.get(params, "mcp_idp_refresh", Map.get(params, :mcp_idp_refresh)))
  end

  defp get_session_identity_claims(conn) do
    conn
    |> get_session(@identity_claims_key)
    |> normalize_identity_claims()
  end

  defp normalize_identity_claims(claims) when is_map(claims) do
    claims
    |> Enum.reject(fn {key, _value} -> sensitive_identity_claim_key?(key) end)
    |> Map.new(fn {key, value} -> {to_string(key), normalize_identity_claim_value(value)} end)
  end

  defp normalize_identity_claims(_claims), do: %{}

  defp normalize_identity_claim_value(value) when is_map(value), do: normalize_identity_claims(value)

  defp normalize_identity_claim_value(value) when is_list(value) do
    value
    |> Enum.take(100)
    |> Enum.map(&normalize_identity_claim_value/1)
  end

  defp normalize_identity_claim_value(value) when is_binary(value), do: String.slice(value, 0, 1_000)
  defp normalize_identity_claim_value(value) when is_boolean(value), do: value
  defp normalize_identity_claim_value(value) when is_integer(value), do: value
  defp normalize_identity_claim_value(value) when is_float(value), do: value
  defp normalize_identity_claim_value(value) when is_atom(value), do: Atom.to_string(value)
  defp normalize_identity_claim_value(_value), do: nil

  defp sensitive_identity_claim_key?(key) do
    key =
      key
      |> to_string()
      |> String.downcase()

    Enum.any?(@sensitive_identity_claim_keys, &String.contains?(key, &1))
  end

  @doc "Returns the path to redirect to after log in."
  # The user was already logged in: send them to their resolved homepage.
  def signed_in_path(%Plug.Conn{assigns: %{current_scope: %Scope{user: %{id: _}} = scope}}) do
    Homepage.resolve(scope).path
  end

  def signed_in_path(_), do: ~p"/"

  @doc """
  Plug for routes that require the user to be authenticated.
  """
  def require_authenticated_user(conn, _opts) do
    if conn.assigns.current_scope && conn.assigns.current_scope.user do
      conn
    else
      conn
      |> put_flash(:error, "You must log in to access this page.")
      |> maybe_store_return_to()
      |> redirect(to: ~p"/users/log-in")
      |> halt()
    end
  end

  @doc """
  Plug for API routes that require the user to be authenticated.

  Returns JSON errors instead of redirecting so API consumers don't need flash.
  """
  def require_authenticated_user_api(conn, _opts) do
    if conn.assigns.current_scope && conn.assigns.current_scope.user do
      conn
    else
      conn
      |> put_status(:unauthorized)
      |> json(%{error: "authentication_required"})
      |> halt()
    end
  end

  @doc """
  Plug for routes that require Oban Web access.

  Access is allowed for users with Jobs management permission.
  """
  def require_oban_access(conn, _opts) do
    scope = conn.assigns[:current_scope]

    cond do
      scope == nil or scope.user == nil ->
        conn
        |> put_flash(:error, "You must log in to access this page.")
        |> maybe_store_return_to()
        |> redirect(to: ~p"/users/log-in")
        |> halt()

      oban_access?(scope) and oban_running?() ->
        conn

      oban_access?(scope) ->
        conn
        |> put_flash(:error, "Oban is not running on this node.")
        |> redirect(to: ~p"/admin/jobs")
        |> halt()

      true ->
        conn
        |> put_flash(:error, "You don't have permission to access this page.")
        |> redirect(to: ~p"/dashboard")
        |> halt()
    end
  end

  @doc """
  Plug for the developer tools under `/dev`.

  Responds 404 while the `:dev_routes` flag is off. When it is on, access needs
  a signed-in user whose effective permissions include managing RBAC.
  """
  def require_dev_tools_access(conn, _opts) do
    case dev_tools_access(conn.assigns[:current_scope]) do
      :ok ->
        conn

      :disabled ->
        conn
        |> send_resp(:not_found, "Not Found")
        |> halt()

      :unauthenticated ->
        conn
        |> put_flash(:error, "You must log in to access this page.")
        |> maybe_store_return_to()
        |> redirect(to: ~p"/users/log-in")
        |> halt()

      :forbidden ->
        conn
        |> put_flash(:error, "You don't have permission to access this page.")
        |> redirect(to: ~p"/dashboard")
        |> halt()
    end
  end

  defp dev_tools_access(scope) do
    cond do
      Application.get_env(:serviceradar_web_ng, :dev_routes) != true -> :disabled
      scope == nil or scope.user == nil -> :unauthenticated
      ServiceRadarWebNG.RBAC.can?(scope, @dev_tools_permission) -> :ok
      true -> :forbidden
    end
  end

  defp maybe_store_return_to(%{method: "GET"} = conn) do
    put_session(conn, :user_return_to, current_path(conn))
  end

  defp maybe_store_return_to(conn), do: conn

  # In a single-deployment UI, Oban access is granted via RBAC, not base role.
  defp oban_access?(%Scope{} = scope) do
    ServiceRadarWebNG.RBAC.can?(scope, "settings.jobs.manage")
  end

  defp oban_access?(_), do: false

  # Validates that a return-to path is a safe, relative path within the application.
  # Prevents open redirect attacks via absolute URLs, protocol-relative URLs, or
  # data/javascript scheme URIs.
  @doc """
  Plug for routes that require the user to be in sudo mode (recently authenticated).
  """
  def require_sudo_mode(conn, _opts) do
    user = conn.assigns.current_scope && conn.assigns.current_scope.user
    sudo_at_unix = get_session(conn, @sudo_at_key)

    if user && sudo_at_unix &&
         ServiceRadarWebNG.Accounts.sudo_mode?(
           user,
           DateTime.from_unix!(sudo_at_unix)
         ) do
      conn
    else
      conn
      |> put_session(:user_return_to, conn.request_path)
      |> put_flash(:error, "Session expired. Please sign in again to access account settings.")
      |> redirect(to: ~p"/users/log-in")
      |> halt()
    end
  end

  # Returns nil for a missing or unsafe path, so the caller falls back to the
  # configured homepage instead of a hard-coded page.
  defp sanitize_return_path(path) when is_binary(path) do
    trimmed = String.trim(path)

    cond do
      trimmed == "/analytics" -> ~p"/dashboard"
      # Must start with a single forward slash (relative path)
      not String.starts_with?(trimmed, "/") -> nil
      # Block protocol-relative URLs (//evil.com)
      String.starts_with?(trimmed, "//") -> nil
      # Block backslash variants (\\evil.com works in some browsers)
      String.contains?(trimmed, "\\") -> nil
      # Safe relative path
      true -> trimmed
    end
  end

  defp sanitize_return_path(_), do: nil

  defp oban_running? do
    case Oban.Registry.whereis(Oban) do
      pid when is_pid(pid) -> true
      _ -> false
    end
  rescue
    _ -> false
  end
end
