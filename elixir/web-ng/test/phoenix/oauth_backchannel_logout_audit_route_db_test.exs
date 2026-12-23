defmodule ServiceRadarWebNGWeb.OAuthBackchannelLogoutAuditRouteDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import ServiceRadarWebNGWeb.MobileOAuthHelpers

  alias ServiceRadar.Security.Events
  alias ServiceRadar.Security.RateLimiter
  alias ServiceRadar.Security.SecurityEvent
  alias ServiceRadarWebNG.OAuth
  alias ServiceRadarWebNG.OAuth.Pkce
  alias ServiceRadarWebNG.OAuth.Server

  @moduletag :web_ng_shared_fixture_db

  @iss "https://idp.example.com"

  setup do
    RateLimiter.clear(:oauth_authorization_code, "127.0.0.1")
    previous = Application.get_env(:serviceradar_web_ng, :mcp_logout_token_verifier)
    previous_flag = Application.get_env(:serviceradar_web_ng, :mcp_enabled, false)
    Application.put_env(:serviceradar_web_ng, :mcp_enabled, true)

    on_exit(fn ->
      Application.put_env(:serviceradar_web_ng, :mcp_enabled, previous_flag)

      if previous,
        do: Application.put_env(:serviceradar_web_ng, :mcp_logout_token_verifier, previous),
        else: Application.delete_env(:serviceradar_web_ng, :mcp_logout_token_verifier)

      RateLimiter.clear(:oauth_authorization_code, "127.0.0.1")
    end)

    %{user: admin_user_fixture()}
  end

  test "an app sign-in ended by the IdP is audited under the logout endpoint", %{user: user} do
    sid = "sid-app-#{System.unique_integer([:positive])}"
    {grant, _tokens} = sign_in(user, installation(), idp_login(sid))

    log_out(sid)

    assert routes(grant, [:oauth_grant_revoked, :oauth_slo_revoked]) ==
             ["/oauth/backchannel-logout", "/oauth/backchannel-logout"]
  end

  test "an MCP sign-in ended by the IdP keeps its earlier route", %{user: user} do
    sid = "sid-mcp-#{System.unique_integer([:positive])}"
    verifier = OAuth.random_token()

    mcp_request = %{
      "client_id" => "serviceradar-mcp",
      "redirect_uri" => "http://127.0.0.1:43721/callback",
      "code_challenge" => Pkce.challenge_s256(verifier),
      "scope" => "mcp read",
      "state" => "state-1"
    }

    {:ok, grant, _url} = Server.complete_authorization(user, mcp_request, idp_login(sid))

    log_out(sid)

    assert routes(grant, [:mcp_oauth_grant_revoked, :mcp_oauth_slo_revoked]) == ["/oauth/token", "/oauth/token"]
  end

  defp log_out(sid) do
    Application.put_env(:serviceradar_web_ng, :mcp_logout_token_verifier, fn _ ->
      {:ok, %{"iss" => @iss, "sid" => sid}}
    end)

    conn =
      build_conn()
      |> Map.put(:remote_ip, {127, 0, 0, 1})
      |> post("/oauth/backchannel-logout", %{"logout_token" => "unused"})

    assert response(conn, 200) == ""
  end

  defp idp_login(sid), do: %{auth_method: :oidc, idp_iss: @iss, idp_sid: sid}

  defp routes(grant, kinds) do
    Events.flush()

    SecurityEvent
    |> Ash.read!(actor: system_actor(), authorize?: false)
    |> Enum.filter(&(&1.kind in kinds and &1.details["grant_id"] == grant.id))
    |> Enum.sort_by(&Enum.find_index(kinds, fn kind -> kind == &1.kind end))
    |> Enum.map(& &1.route)
  end
end
