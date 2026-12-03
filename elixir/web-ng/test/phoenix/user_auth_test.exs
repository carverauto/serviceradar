defmodule ServiceRadarWebNGWeb.UserAuthTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false

  import ServiceRadarWebNG.AccountsFixtures

  alias Phoenix.LiveView
  alias Phoenix.Socket.Broadcast
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Auth.Guardian
  alias ServiceRadarWebNGWeb.UserAuth

  @moduletag :web_ng_shared_fixture_db

  setup %{conn: conn} do
    conn =
      conn
      |> Map.replace!(:secret_key_base, ServiceRadarWebNGWeb.Endpoint.config(:secret_key_base))
      |> init_test_session(%{})

    user = user_fixture()
    %{user: user, conn: conn}
  end

  describe "log_out_user/1" do
    test "clears session and redirects", %{conn: conn} do
      conn =
        conn
        |> put_session("user_token", "some_token")
        |> put_session(:live_socket_id, "users_sessions:123")
        |> UserAuth.log_out_user()

      refute get_session(conn, "user_token")
      assert redirected_to(conn) == ~p"/"
    end

    test "broadcasts to the given live_socket_id", %{conn: conn} do
      live_socket_id = "users_sessions:abcdef-token"
      ServiceRadarWebNGWeb.Endpoint.subscribe(live_socket_id)

      conn
      |> put_session(:live_socket_id, live_socket_id)
      |> UserAuth.log_out_user()

      assert_receive %Broadcast{event: "disconnect", topic: ^live_socket_id}
    end

    test "works even if user is already logged out", %{conn: conn} do
      conn = UserAuth.log_out_user(conn)
      refute get_session(conn, "user_token")
      assert redirected_to(conn) == ~p"/"
    end

    test "revokes both access and refresh tokens on logout", %{conn: conn, user: user} do
      {:ok, conn} = UserAuth.put_user_session(conn, user)
      access_token = get_session(conn, "user_token")
      refresh_token = get_session(conn, "user_refresh_token")

      assert is_binary(access_token)
      assert is_binary(refresh_token)

      logged_out_conn = UserAuth.log_out_user(conn)
      refute get_session(logged_out_conn, "user_token")
      refute get_session(logged_out_conn, "user_refresh_token")

      assert {:error, :revoked} = Guardian.verify_token(access_token, token_type: "access")
      assert {:error, :revoked} = Guardian.verify_token(refresh_token, token_type: "refresh")
    end
  end

  describe "put_user_session/3" do
    test "stores access token, refresh token, session_started_at, and session_last_active_at", %{
      conn: conn,
      user: user
    } do
      {:ok, conn} = UserAuth.put_user_session(conn, user)

      access_token = get_session(conn, "user_token")
      refresh_token = get_session(conn, "user_refresh_token")
      started_at = get_session(conn, :session_started_at)
      last_active_at = get_session(conn, "session_last_active_at")

      assert {:ok, verified_user, access_claims} = Guardian.verify_token(access_token, token_type: "access")
      assert verified_user.id == user.id
      assert access_claims["typ"] == "access"

      assert {:ok, refresh_user, refresh_claims} = Guardian.verify_token(refresh_token, token_type: "refresh")
      assert refresh_user.id == user.id
      assert refresh_claims["typ"] == "refresh"

      assert is_integer(started_at)
      assert is_integer(last_active_at)
      assert last_active_at >= started_at
    end
  end

  describe "fetch_current_scope_for_user/2" do
    test "assigns nil to current_scope when no token in session", %{conn: conn} do
      conn = UserAuth.fetch_current_scope_for_user(conn, [])
      assert conn.assigns.current_scope.user == nil
    end

    test "assigns nil to current_scope with invalid token", %{conn: conn} do
      conn =
        conn
        |> put_session("user_token", "invalid_token")
        |> UserAuth.fetch_current_scope_for_user([])

      assert conn.assigns.current_scope.user == nil
    end

    test "keeps fresh session token stable without burst churn while recording timestamps", %{
      conn: conn,
      user: user
    } do
      {:ok, token, _claims} = Guardian.create_access_token(user)

      conn =
        conn
        |> put_session("user_token", token)
        |> UserAuth.fetch_current_scope_for_user([])

      assert get_session(conn, "user_token") == token
      assert is_integer(get_session(conn, :session_started_at))
      assert is_integer(get_session(conn, "session_last_active_at"))
      assert conn.assigns.current_scope.user.id == user.id
    end

    test "rotates session token when remaining TTL is below renewal threshold", %{
      conn: conn,
      user: user
    } do
      {:ok, token, _claims} = Guardian.create_access_token(user, ttl: {10, :minute})
      {:ok, refresh_token, _refresh_claims} = Guardian.create_refresh_token(user)
      now = System.system_time(:second)

      conn =
        conn
        |> put_session("user_token", token)
        |> put_session("user_refresh_token", refresh_token)
        |> put_session(:session_started_at, now - 3_000)
        |> put_session("session_last_active_at", now - 300)
        |> UserAuth.fetch_current_scope_for_user([])

      refreshed_token = get_session(conn, "user_token")
      assert is_binary(refreshed_token)
      assert refreshed_token != token
      assert get_session(conn, "user_refresh_token") == refresh_token
      assert get_session(conn, "session_last_active_at") >= now
      assert conn.assigns.current_scope.user.id == user.id
    end

    test "recovers an expired access token using refresh token when within idle and absolute timeouts", %{
      conn: conn,
      user: user
    } do
      {:ok, expired_access, _claims} = Guardian.create_access_token(user, ttl: {-5, :minute})
      {:ok, refresh_token, _refresh_claims} = Guardian.create_refresh_token(user)
      now = System.system_time(:second)

      conn =
        conn
        |> put_session("user_token", expired_access)
        |> put_session("user_refresh_token", refresh_token)
        |> put_session(:session_started_at, now - 4_200)
        |> put_session("session_last_active_at", now - 600)
        |> UserAuth.fetch_current_scope_for_user([])

      new_access_token = get_session(conn, "user_token")
      assert is_binary(new_access_token)
      assert new_access_token != expired_access
      assert {:ok, verified_user, _claims} = Guardian.verify_token(new_access_token, token_type: "access")
      assert verified_user.id == user.id
      assert get_session(conn, "user_refresh_token") == refresh_token
      assert get_session(conn, "session_last_active_at") >= now
      assert conn.assigns.current_scope.user.id == user.id
    end

    test "rejects and clears session when idle_timeout_seconds has elapsed even with valid refresh token", %{
      conn: conn,
      user: user
    } do
      {:ok, expired_access, _claims} = Guardian.create_access_token(user, ttl: {-5, :minute})
      {:ok, refresh_token, _refresh_claims} = Guardian.create_refresh_token(user)
      now = System.system_time(:second)

      conn =
        conn
        |> put_session("user_token", expired_access)
        |> put_session("user_refresh_token", refresh_token)
        |> put_session(:session_started_at, now - 7_200)
        |> put_session("session_last_active_at", now - 3_700)
        |> UserAuth.fetch_current_scope_for_user([])

      assert conn.assigns.current_scope.user == nil
      refute get_session(conn, "user_token")
      refute get_session(conn, "user_refresh_token")
    end

    test "concurrent requests with the same cookie do not clobber or revoke the session", %{
      conn: conn,
      user: user
    } do
      {:ok, expired_access, _claims} = Guardian.create_access_token(user, ttl: {-5, :minute})
      {:ok, refresh_token, _refresh_claims} = Guardian.create_refresh_token(user)
      now = System.system_time(:second)

      base_conn =
        conn
        |> put_session("user_token", expired_access)
        |> put_session("user_refresh_token", refresh_token)
        |> put_session(:session_started_at, now - 4_000)
        |> put_session("session_last_active_at", now - 300)

      results =
        1..6
        |> Task.async_stream(
          fn _ -> UserAuth.fetch_current_scope_for_user(base_conn, []) end,
          max_concurrency: 6
        )
        |> Enum.map(fn {:ok, result_conn} -> result_conn end)

      for result_conn <- results do
        assert result_conn.assigns.current_scope.user.id == user.id
        assert is_binary(get_session(result_conn, "user_token"))
        assert get_session(result_conn, "user_refresh_token") == refresh_token
      end

      assert {:ok, _user, _claims} = Guardian.verify_token(refresh_token, token_type: "refresh")
    end

    test "assigns sanitized session identity claims to current_scope", %{conn: conn, user: user} do
      {:ok, token, _claims} = Guardian.create_access_token(user)

      conn =
        conn
        |> put_session("user_token", token)
        |> put_session("identity_claims", %{
          "groups" => ["linux-admins"],
          "id_token" => "raw-id-token",
          "nested" => %{"refresh_token" => "raw-refresh-token", "department" => "ops"}
        })
        |> UserAuth.fetch_current_scope_for_user([])

      assert conn.assigns.current_scope.identity_claims["groups"] == ["linux-admins"]
      assert conn.assigns.current_scope.identity_claims["nested"]["department"] == "ops"
      refute Map.has_key?(conn.assigns.current_scope.identity_claims, "id_token")
      refute Map.has_key?(conn.assigns.current_scope.identity_claims["nested"], "refresh_token")
    end

    test "clears session when absolute timeout has elapsed", %{conn: conn, user: user} do
      original_config = Application.get_env(:serviceradar_web_ng, :session, [])

      on_exit(fn ->
        Application.put_env(:serviceradar_web_ng, :session, original_config)
      end)

      Application.put_env(
        :serviceradar_web_ng,
        :session,
        Keyword.merge(original_config, absolute_timeout_seconds: 1, idle_timeout_seconds: 3600)
      )

      {:ok, token, _claims} = Guardian.create_access_token(user)
      started_at = System.system_time(:second) - 5

      conn =
        conn
        |> put_session("user_token", token)
        |> put_session(:session_started_at, started_at)
        |> UserAuth.fetch_current_scope_for_user([])

      assert conn.assigns.current_scope.user == nil
      refute get_session(conn, "user_token")
    end
  end

  describe "on_mount :mount_current_scope" do
    test "assigns nil to current_scope when no token in session", %{conn: conn} do
      session = get_session(conn)

      socket = %LiveView.Socket{
        endpoint: ServiceRadarWebNGWeb.Endpoint,
        assigns: %{__changed__: %{}, flash: %{}}
      }

      {:cont, updated_socket} =
        UserAuth.on_mount(:mount_current_scope, %{}, session, socket)

      assert updated_socket.assigns.current_scope.user == nil
    end

    test "assigns nil to current_scope with invalid token", %{conn: conn} do
      session = conn |> put_session("user_token", "invalid_token") |> get_session()

      socket = %LiveView.Socket{
        endpoint: ServiceRadarWebNGWeb.Endpoint,
        assigns: %{__changed__: %{}, flash: %{}}
      }

      {:cont, updated_socket} =
        UserAuth.on_mount(:mount_current_scope, %{}, session, socket)

      assert updated_socket.assigns.current_scope.user == nil
    end
  end

  describe "on_mount :require_authenticated" do
    test "redirects to login page if there isn't a valid token", %{conn: conn} do
      session = conn |> put_session("user_token", "invalid_token") |> get_session()

      socket = %LiveView.Socket{
        endpoint: ServiceRadarWebNGWeb.Endpoint,
        assigns: %{__changed__: %{}, flash: %{}}
      }

      {:halt, updated_socket} = UserAuth.on_mount(:require_authenticated, %{}, session, socket)
      assert updated_socket.assigns.current_scope.user == nil
    end

    test "redirects to login page if there isn't a token", %{conn: conn} do
      session = get_session(conn)

      socket = %LiveView.Socket{
        endpoint: ServiceRadarWebNGWeb.Endpoint,
        assigns: %{__changed__: %{}, flash: %{}}
      }

      {:halt, updated_socket} = UserAuth.on_mount(:require_authenticated, %{}, session, socket)
      assert updated_socket.assigns.current_scope.user == nil
    end
  end

  describe "require_authenticated_user/2" do
    setup %{conn: conn} do
      %{conn: UserAuth.fetch_current_scope_for_user(conn, [])}
    end

    test "redirects if user is not authenticated", %{conn: conn} do
      conn = conn |> fetch_flash() |> UserAuth.require_authenticated_user([])
      assert conn.halted

      assert redirected_to(conn) == ~p"/users/log-in"

      assert Phoenix.Flash.get(conn.assigns.flash, :error) ==
               "You must log in to access this page."
    end

    test "stores the path to redirect to on GET", %{conn: conn} do
      halted_conn =
        %{conn | path_info: ["foo"], query_string: ""}
        |> fetch_flash()
        |> UserAuth.require_authenticated_user([])

      assert halted_conn.halted
      assert get_session(halted_conn, :user_return_to) == "/foo"

      halted_conn =
        %{conn | path_info: ["foo"], query_string: "bar=baz"}
        |> fetch_flash()
        |> UserAuth.require_authenticated_user([])

      assert halted_conn.halted
      assert get_session(halted_conn, :user_return_to) == "/foo?bar=baz"

      halted_conn =
        %{conn | path_info: ["foo"], query_string: "bar", method: "POST"}
        |> fetch_flash()
        |> UserAuth.require_authenticated_user([])

      assert halted_conn.halted
      refute get_session(halted_conn, :user_return_to)
    end

    test "does not redirect if user is authenticated", %{conn: conn, user: user} do
      conn =
        conn
        |> assign(:current_scope, Scope.for_user(user))
        |> UserAuth.require_authenticated_user([])

      refute conn.halted
      refute conn.status
    end
  end

  describe "disconnect_sessions/1" do
    test "broadcasts disconnect messages for each user ID" do
      user_ids = ["user-id-1", "user-id-2"]

      for user_id <- user_ids do
        ServiceRadarWebNGWeb.Endpoint.subscribe("users_sessions:#{user_id}")
      end

      UserAuth.disconnect_sessions(user_ids)

      assert_receive %Broadcast{
        event: "disconnect",
        topic: "users_sessions:user-id-1"
      }

      assert_receive %Broadcast{
        event: "disconnect",
        topic: "users_sessions:user-id-2"
      }
    end
  end

  describe "POST /auth/session/keepalive and >1h Horizon proxy continuity" do
    setup do
      prev_client = Application.get_env(:serviceradar_web_ng, :horizon_proxy_http_client)
      prev_resolver = Application.get_env(:serviceradar_web_ng, :horizon_proxy_upstream_resolver)

      on_exit(fn ->
        restore_env(:horizon_proxy_http_client, prev_client)
        restore_env(:horizon_proxy_upstream_resolver, prev_resolver)
      end)

      :ok
    end

    test "rejects unauthenticated keepalive with 401", %{conn: conn} do
      conn = post(conn, ~p"/auth/session/keepalive")
      assert json_response(conn, 401) == %{"error" => "authentication_required"}
    end

    test "rejects keepalive when idle_timeout_seconds has elapsed and clears session", %{
      conn: conn,
      user: user
    } do
      {:ok, token, _claims} = Guardian.create_access_token(user)
      {:ok, refresh_token, _refresh_claims} = Guardian.create_refresh_token(user)
      now = System.system_time(:second)

      conn =
        conn
        |> put_session("user_token", token)
        |> put_session("user_refresh_token", refresh_token)
        |> put_session(:session_started_at, now - 7_200)
        |> put_session("session_last_active_at", now - 3_700)
        |> post(~p"/auth/session/keepalive")

      assert json_response(conn, 401) == %{"error" => "authentication_required"}
      refute get_session(conn, "user_token")
      refute get_session(conn, "user_refresh_token")
    end

    test "renews session cookie on keepalive after >1h active session and Horizon proxy calls succeed", %{
      conn: conn,
      user: user
    } do
      Application.put_env(:serviceradar_web_ng, :horizon_proxy_upstream_resolver, fn ->
        {:ok, %{base_url: "https://api.horizon.serviceradar.cloud", api_key: "hrz_test_key"}}
      end)

      Application.put_env(:serviceradar_web_ng, :horizon_proxy_http_client, fn req_opts ->
        {:ok,
         %Req.Response{
           status: 200,
           headers: %{"content-type" => ["application/json"]},
           body: Jason.encode!(%{"url" => req_opts[:url]})
         }}
      end)

      {:ok, initial_token, _claims} = Guardian.create_access_token(user)
      {:ok, refresh_token, _refresh_claims} = Guardian.create_refresh_token(user)
      now = System.system_time(:second)
      started_at = now - 5_400
      previous_active_at = now - 900

      keepalive_conn =
        conn
        |> put_session("user_token", initial_token)
        |> put_session("user_refresh_token", refresh_token)
        |> put_session(:session_started_at, started_at)
        |> put_session("session_last_active_at", previous_active_at)
        |> post(~p"/auth/session/keepalive")

      assert response(keepalive_conn, 204) == ""
      assert get_resp_header(keepalive_conn, "cache-control") == ["no-store"]
      assert get_resp_header(keepalive_conn, "set-cookie") != []

      renewed_token = get_session(keepalive_conn, "user_token")
      assert is_binary(renewed_token)
      assert renewed_token != initial_token
      assert get_session(keepalive_conn, "user_refresh_token") == refresh_token
      assert get_session(keepalive_conn, "session_last_active_at") >= now

      for path <- [
            "/api/horizon/v1/bgp/sankey?limit=10",
            "/api/horizon/v1/bgp/watchlist",
            "/api/horizon/v1/bgp/watchlist/events"
          ] do
        proxy_conn =
          keepalive_conn
          |> recycle()
          |> get(path)

        assert proxy_conn.status == 200
      end
    end
  end

  defp restore_env(key, nil), do: Application.delete_env(:serviceradar_web_ng, key)
  defp restore_env(key, val), do: Application.put_env(:serviceradar_web_ng, key, val)
end
