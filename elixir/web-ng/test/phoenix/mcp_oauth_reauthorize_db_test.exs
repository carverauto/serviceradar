defmodule ServiceRadarWebNGWeb.McpOAuthReauthorizeDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import ServiceRadarWebNGWeb.MobileOAuthHelpers

  alias ServiceRadar.Security.RateLimiter
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.OAuth
  alias ServiceRadarWebNG.OAuth.Pkce
  alias ServiceRadarWebNG.OAuth.Server
  alias ServiceRadarWebNGWeb.Auth.ConfigCache
  alias ServiceRadarWebNGWeb.OAuthAuthorizeController

  @moduletag :web_ng_shared_fixture_db

  @redirect "http://127.0.0.1:43721/callback"
  @sso %{"service_radar_auth_method" => "oidc", "iss" => "https://idp.example.com", "sid" => "sid-1"}

  setup do
    RateLimiter.clear(:oauth_authorize, "127.0.0.1")
    RateLimiter.clear(:oauth_authorization_code, "127.0.0.1")
    previous_flag = Application.get_env(:serviceradar_web_ng, :mcp_enabled, false)
    Application.put_env(:serviceradar_web_ng, :mcp_enabled, true)

    expires_at = System.monotonic_time(:millisecond) + to_timeout(minute: 5)
    :ets.insert(ConfigCache, {:auth_settings, %{is_enabled: true, mode: :active_sso, provider_type: :oidc}, expires_at})

    on_exit(fn ->
      Application.put_env(:serviceradar_web_ng, :mcp_enabled, previous_flag)
      if :ets.whereis(ConfigCache) != :undefined, do: :ets.delete(ConfigCache, :auth_settings)
      RateLimiter.clear(:oauth_authorize, "127.0.0.1")
      RateLimiter.clear(:oauth_authorization_code, "127.0.0.1")
    end)

    %{user: admin_user_fixture()}
  end

  # As before this change: an MCP user with remembered consent whose provider
  # issues no refresh token gets a code without another IdP login.
  test "remembered MCP consent issues a code to an SSO login that never had an IdP token", %{user: user} do
    {:ok, _grant, _url} = Server.complete_authorization(user, request(challenge()), sso())

    conn = authorize(user, challenge())

    assert %URI{host: "127.0.0.1", query: query} = URI.parse(redirected_to(conn))
    assert URI.decode_query(query)["code"]
  end

  # The guard against approving a finished request protects an installation's
  # sign-in. MCP shares one grant, so a challenge it used before may come again.
  test "an MCP client may authorize again with a challenge it has already exchanged", %{user: user} do
    {challenge, verifier} = pkce()
    {:ok, _grant, url} = Server.complete_authorization(user, request(challenge), sso())
    assert exchange(code(url), verifier)

    assert {:ok, _grant, _url} = Server.complete_authorization(user, request(challenge), sso())
  end

  test "the mobile client is still refused a request it has already exchanged", %{user: user} do
    phone = installation()
    sign_in(user, phone)

    assert Server.complete_authorization(user, phone.params, %{auth_method: :password}) == {:error, :already_completed}
  end

  defp authorize(user, challenge) do
    params = Map.merge(request(challenge), %{"response_type" => "code", "code_challenge_method" => "S256"})

    build_conn()
    |> Map.put(:remote_ip, {127, 0, 0, 1})
    |> init_test_session(%{})
    |> assign(:current_scope, %Scope{user: user, identity_claims: @sso})
    |> OAuthAuthorizeController.new(params)
  end

  defp exchange(code, verifier) do
    params = %{
      "grant_type" => "authorization_code",
      "code" => code,
      "redirect_uri" => @redirect,
      "client_id" => "serviceradar-mcp",
      "code_verifier" => verifier
    }

    build_conn() |> Map.put(:remote_ip, {127, 0, 0, 1}) |> post("/oauth/token", params) |> json_response(200)
  end

  defp request(challenge) do
    %{
      "client_id" => "serviceradar-mcp",
      "redirect_uri" => @redirect,
      "code_challenge" => challenge,
      "scope" => "mcp read",
      "state" => "state-1"
    }
  end

  defp sso, do: %{auth_method: :oidc, idp_iss: "https://idp.example.com", idp_sid: "sid-1"}

  defp challenge, do: elem(pkce(), 0)

  defp pkce do
    verifier = OAuth.random_token()
    {Pkce.challenge_s256(verifier), verifier}
  end
end
