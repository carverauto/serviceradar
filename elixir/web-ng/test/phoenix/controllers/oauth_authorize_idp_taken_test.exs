defmodule ServiceRadarWebNGWeb.OAuthAuthorizeIdpTakenTest do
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

    expires_at = System.monotonic_time(:millisecond) + to_timeout(minute: 5)
    :ets.insert(ConfigCache, {:auth_settings, %{is_enabled: true, mode: :active_sso, provider_type: :oidc}, expires_at})
    on_exit(fn -> if :ets.whereis(ConfigCache) != :undefined, do: :ets.delete(ConfigCache, :auth_settings) end)
  end

  # Only a token that was issued and then taken needs a new IdP login.
  test "an SSO login whose provider issued no refresh token goes straight to consent, every time" do
    first = authorize(login(nil), @sso)
    assert redirected_to(first) == "/oauth/consent"
    assert first |> get_session() |> authorize(@sso) |> redirected_to() == "/oauth/consent"
  end

  test "a token an earlier authorization took sends the next one back to the IdP" do
    first = authorize(login("idp-token-1"), @sso)
    assert first |> get_session() |> conn_with() |> IdP.token_taken?()
    assert first |> get_session() |> authorize(@sso) |> redirected_to() == "/auth/oidc"
  end

  test "a new login, with or without a token, clears the record of a taken one" do
    taken = "idp-token-1" |> login() |> authorize(@sso) |> get_session()

    refute taken |> conn_with() |> IdP.put_login_token(nil) |> IdP.token_taken?()

    refute taken
           |> Map.delete("mcp_oauth_request")
           |> conn_with()
           |> IdP.put_login_token("idp-token-2")
           |> IdP.token_taken?()
  end

  test "a token a login gave straight to a waiting request counts as taken" do
    waiting = %{"mcp_oauth_request" => %{"client_id" => "serviceradar-mobile"}}
    assert waiting |> conn_with() |> IdP.put_login_token("idp-token-1") |> IdP.token_taken?()
  end

  defp authorize(session, claims) do
    user = %User{id: "3f0c2a44-7f0e-4e0b-8a53-0d1f5b6c7a81", email: "user@example.com", role: :viewer, status: :active}

    session
    |> conn_with()
    |> assign(:current_scope, %Scope{user: user, identity_claims: claims})
    |> OAuthAuthorizeController.new(MobileOAuthHelpers.installation().params)
  end

  defp login(token), do: %{} |> conn_with() |> IdP.put_login_token(token) |> get_session()

  defp conn_with(session), do: init_test_session(build_conn(), session)

  defp ensure_started(name, child), do: if(is_nil(Process.whereis(name)), do: start_supervised!(child))
end
