defmodule ServiceRadarWebNGWeb.Auth.SessionRenewalRuleTest do
  # async: false -- the settings and the break-glass switch are application configuration.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Phoenix.ConnTest, only: [build_conn: 0, init_test_session: 2]
  import Plug.Conn, only: [assign: 3, get_session: 2]
  import ServiceRadarWebNGWeb.SignInPolicyHelpers

  alias ServiceRadar.Identity.User
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Auth.Guardian
  alias ServiceRadarWebNG.Auth.TokenRevocation
  alias ServiceRadarWebNGWeb.Auth.ConfigCache
  alias ServiceRadarWebNGWeb.UserAuth

  @moduletag :db_free

  @sso %{"service_radar_auth_method" => "oidc", "iss" => "https://idp.example.com"}
  @gateway %{"service_radar_auth_method" => "gateway"}
  @gateway_without_marker %{"iss" => "https://gateway.example.com"}

  setup do
    {:ok, _apps} = Application.ensure_all_started(:phoenix_pubsub)
    if is_nil(Process.whereis(ServiceRadar.PubSub)), do: start_supervised!({Phoenix.PubSub, name: ServiceRadar.PubSub})
    if is_nil(Process.whereis(ConfigCache)), do: start_supervised!(ConfigCache)
    restore_sign_in_policy_on_exit()
    put_auth_mode(:active_sso)
  end

  test "a password session is renewed only while its account may sign in with a password" do
    assert {:ok, conn} = renew(user(local_login_enabled: true), %{})
    assert get_session(conn, "user_token") != "token"

    assert {:error, conn} = renew(user(), %{})
    assert get_session(conn, "user_token") == nil
    assert get_session(conn, "user_refresh_token") == nil
  end

  test "a password session under break glass lasts as long as the switch is on" do
    put_break_glass(true)
    assert {:ok, _conn} = renew(user(), %{})

    put_break_glass(false)
    assert {:error, _conn} = renew(user(), %{})
  end

  test "single sign-on and gateway sessions never ask" do
    for claims <- [@sso, @gateway, @gateway_without_marker] do
      assert {:ok, conn} = renew(user(hashed_password: nil), claims)
      assert get_session(conn, "user_token") != "token"
    end
  end

  test "settings that cannot be read renew nothing and end nothing" do
    put_auth_mode({:error, :unavailable})
    {:ok, valid, _claims} = Guardian.create_access_token(user())

    capture_log(fn ->
      assert {:ok, conn} = renew(user(), %{}, valid)
      assert get_session(conn, "user_token") == valid

      # A token that has run out carries nobody further, and the next request asks again.
      assert {:error, conn} = renew(user(), %{})
      assert get_session(conn, "user_refresh_token") == "refresh"
    end)
  end

  test "a revocation that cannot be read renews nothing and ends nothing" do
    # This suite runs without a database, so every read of a revocation fails.
    user = user(local_login_enabled: true)
    {:ok, valid, %{"iat" => issued_at}} = Guardian.create_access_token(user)

    capture_log(fn ->
      assert TokenRevocation.check_user_revoked(user.id, issued_at) == {:error, :revocation_unavailable}

      assert {:ok, conn} = renew(user, %{}, valid)
      assert get_session(conn, "user_token") == valid
    end)
  end

  test "a session starts only if its password is still confirmed once the tokens exist" do
    conn = init_test_session(build_conn(), %{})

    assert UserAuth.put_user_session(conn, user(), %{confirm: fn -> {:error, :password_changed} end}) ==
             {:error, :password_changed}

    assert {:ok, conn} = UserAuth.put_user_session(conn, user(), %{confirm: fn -> :ok end})
    assert is_binary(get_session(conn, "user_token"))
  end

  defp renew(user, claims, token \\ "token") do
    now = System.system_time(:second)

    build_conn()
    |> init_test_session(%{
      "user_token" => token,
      "user_refresh_token" => "refresh",
      "identity_claims" => claims,
      "session_last_active_at" => now,
      session_started_at: now
    })
    |> assign(:current_scope, Scope.for_user(user, identity_claims: claims))
    |> UserAuth.keepalive_session()
  end

  defp user(attrs \\ []) do
    struct!(
      User,
      Keyword.merge(
        [id: Ecto.UUID.generate(), email: "person@example.com", role: :viewer, hashed_password: "hash"],
        attrs
      )
    )
  end
end
