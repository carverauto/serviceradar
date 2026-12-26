defmodule ServiceRadarWebNGWeb.OAuthAuthorizeControllerTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Plug.Conn

  alias ServiceRadar.Identity.User
  alias ServiceRadar.Security.RateLimiter
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.OAuth.IdP
  alias ServiceRadarWebNGWeb.Auth.ConfigCache
  alias ServiceRadarWebNGWeb.MobileOAuthHelpers
  alias ServiceRadarWebNGWeb.OAuthAuthorizeController

  @moduletag :db_free

  @sso %{"service_radar_auth_method" => "oidc", "iss" => "https://idp.example.com", "sid" => "sid-1"}

  setup do
    {:ok, _apps} = Application.ensure_all_started(:phoenix_pubsub)
    ensure_started(ServiceRadar.PubSub, {Phoenix.PubSub, name: ServiceRadar.PubSub})
    ensure_started(ConfigCache, {ConfigCache, ttl_ms: 60_000})
    ensure_started(RateLimiter, RateLimiter)
    :ets.delete_all_objects(RateLimiter.__table__())

    put_settings(%{is_enabled: true, mode: :active_sso, provider_type: :oidc})
    on_exit(fn -> if :ets.whereis(ConfigCache) != :undefined, do: :ets.delete(ConfigCache, :auth_settings) end)
  end

  test "an SSO login gives its IdP token to one authorization, and the next one logs in again" do
    first = authorize(login("idp-token-1"), @sso)
    assert redirected_to(first) == "/oauth/consent"
    assert idp_token(first) == "idp-token-1"

    second = authorize(get_session(first), @sso)
    assert redirected_to(second) == "/auth/oidc"
    assert get_session(second, :user_return_to) == "/oauth/consent"
    assert idp_token(second) == nil

    # The login it starts returns to consent with a token of its own.
    after_login = second |> get_session() |> conn_with() |> IdP.put_login_token("idp-token-2")
    assert idp_token(after_login) == "idp-token-2"
  end

  test "a login that answers the return to the IdP without a token does not loop" do
    first = authorize(login("idp-token-1"), @sso)
    second = authorize(get_session(first), @sso)
    assert redirected_to(second) == "/auth/oidc"

    after_login = second |> get_session() |> conn_with() |> IdP.put_login_token(nil)
    assert get_session(after_login, :user_return_to) == "/oauth/consent"
    assert idp_token(after_login) == nil
    assert after_login |> get_session() |> authorize(@sso) |> redirected_to() == "/oauth/consent"
  end

  test "a new login forgets the previous login's token" do
    session = "idp-token-1" |> login() |> conn_with() |> IdP.put_login_token(nil) |> get_session()
    assert session |> conn_with() |> IdP.hand_over() |> idp_token() == nil
  end

  test "a token an earlier release already gave to a grant is not used again" do
    conn = authorize(%{"mcp_idp_refresh" => "idp-token-0"}, @sso)
    assert redirected_to(conn) == "/auth/oidc"
    refute "idp-token-0" in Map.values(get_session(conn))
  end

  test "a local login goes straight to consent" do
    assert %{} |> authorize(%{}) |> redirected_to() == "/oauth/consent"
  end

  test "an old SSO session goes to consent when SSO has been turned off" do
    put_settings(%{is_enabled: false, mode: :password_only, provider_type: nil})
    assert %{} |> authorize(@sso) |> redirected_to() == "/oauth/consent"
  end

  test "a signed-in user gets 60 requests a minute without using up a colleague's" do
    for _ <- 1..60, do: assert(redirected_to(authorize(%{}, %{})) == "/oauth/consent")

    denied = authorize(%{}, %{})
    assert json_response(denied, 429)["error"] == "slow_down"
    assert [_seconds] = get_resp_header(denied, "retry-after")

    colleague = "0b7d6c1e-3a52-4f0d-9d6b-6f2f3f9f7c10"
    assert %{} |> authorize(%{}, colleague) |> redirected_to() == "/oauth/consent"
  end

  test "people who are not signed in yet share 600 requests a minute per address" do
    anonymous = fn -> OAuthAuthorizeController.new(conn_with(%{}), MobileOAuthHelpers.installation().params) end

    for _ <- 1..600, do: assert(anonymous.().status == 302)

    assert json_response(anonymous.(), 429)["error"] == "slow_down"
    assert %{} |> authorize(%{}) |> redirected_to() == "/oauth/consent"
  end

  test "stores a sanitized login_hint in the session and clears stale hints when omitted or invalid" do
    params = Map.put(MobileOAuthHelpers.installation().params, "login_hint", " operator@example.com ")
    conn = OAuthAuthorizeController.new(conn_with(%{}), params)

    assert redirected_to(conn) == "/users/log-in"
    assert get_session(conn, "oauth_login_hint") == "operator@example.com"

    # Invalid login_hint values are ignored and do not keep a previous hint alive.
    bad_params = Map.put(MobileOAuthHelpers.installation().params, "login_hint", "bad\r\nvalue")
    cleared = OAuthAuthorizeController.new(conn_with(%{"oauth_login_hint" => "operator@example.com"}), bad_params)
    assert redirected_to(cleared) == "/users/log-in"
    assert get_session(cleared, "oauth_login_hint") == nil

    # Omitting login_hint clears any prior hint from the session.
    omitted =
      OAuthAuthorizeController.new(
        conn_with(%{"oauth_login_hint" => "operator@example.com"}),
        MobileOAuthHelpers.installation().params
      )

    assert redirected_to(omitted) == "/users/log-in"
    assert get_session(omitted, "oauth_login_hint") == nil
  end

  defp authorize(session, claims, user_id \\ "3f0c2a44-7f0e-4e0b-8a53-0d1f5b6c7a81") do
    user = %User{id: user_id, email: "user@example.com", role: :viewer, status: :active}

    session
    |> conn_with()
    |> assign(:current_scope, %Scope{user: user, identity_claims: claims})
    |> OAuthAuthorizeController.new(MobileOAuthHelpers.installation().params)
  end

  defp login(token), do: %{} |> conn_with() |> IdP.put_login_token(token) |> get_session()

  defp conn_with(session), do: init_test_session(build_conn(), session)

  # What the consent page reads.
  defp idp_token(conn), do: IdP.from_session(get_session(conn), nil).idp_refresh_token

  defp ensure_started(name, child), do: if(is_nil(Process.whereis(name)), do: start_supervised!(child))

  defp put_settings(settings) do
    expires_at = System.monotonic_time(:millisecond) + to_timeout(minute: 5)
    :ets.insert(ConfigCache, {:auth_settings, settings, expires_at})
    :ok
  end
end
