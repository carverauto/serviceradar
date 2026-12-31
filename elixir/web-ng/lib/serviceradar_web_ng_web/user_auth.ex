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
  import ServiceRadarWebNGWeb.UserAuth.Claims

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Auth.Guardian
  alias ServiceRadarWebNG.Homepage
  alias ServiceRadarWebNGWeb.UserAuth.Request
  alias ServiceRadarWebNGWeb.UserAuth.Session

  @session_started_key :session_started_at
  @last_active_key "session_last_active_at"
  @user_token_key "user_token"
  @user_refresh_token_key "user_refresh_token"
  @identity_claims_key "identity_claims"
  @sudo_at_key "sudo_authenticated_at"
  # The permission that guards role profiles, so only full administrators hold it.
  @dev_tools_permission "settings.rbac.manage"

  @doc """
  Logs the user in by creating a Guardian session token.

  Stores the token in the session and sets up the live socket ID for
  broadcasting disconnects on logout.

  `:confirm` in `params` is a function that is asked once the tokens exist. The
  session starts only if it still answers `:ok`.
  """
  def log_in_user(conn, user, params \\ %{}) do
    case begin_session(conn, user, params) do
      {:ok, conn, path} ->
        redirect(conn, to: path)

      {:error, _reason} ->
        conn
        |> clear_flash()
        |> put_flash(:error, "Unable to complete sign-in. Please try again.")
        |> redirect(to: ~p"/users/log-in")
    end
  end

  @doc "Start the same session for form and JSON sign-ins, preserving pending OAuth consent."
  def begin_session(conn, user, params) do
    return_to = sanitize_return_path(get_session(conn, :user_return_to) || params["return_to"])

    with {:ok, conn} <- put_user_session(conn, user, params) do
      landing(conn, user, params, return_to)
    end
  end

  defp landing(conn, _user, _params, path) when is_binary(path), do: {:ok, conn, path}

  defp landing(conn, user, params, nil) do
    landing = Homepage.resolve(create_scope(user, identity_claims: params_identity_claims(params)))
    {:ok, maybe_flash_unavailable_homepage(conn, landing), landing.path}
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
    claims = Session.token_claims(params_identity_claims(params))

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
       |> delete_session(:passkey_browser)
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

  defdelegate keepalive_session(conn), to: Session
  defdelegate session_permitted?(identity_claims, user), to: Session
  defdelegate fetch_current_scope_for_user(conn, opts), to: Request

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
        case Session.verify_live_session_user(session) do
          {:ok, user} ->
            {user, normalize_identity_claims(session[@identity_claims_key])}

          :error ->
            {nil, %{}}
        end

      create_scope(user, identity_claims: identity_claims)
    end)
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
