defmodule ServiceRadarWebNGWeb.OAuthRememberedConsentRefusalDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  alias ServiceRadar.Identity.McpOAuthCode
  alias ServiceRadar.Identity.McpOAuthGrant
  alias ServiceRadar.Security.RateLimiter
  alias ServiceRadarWebNG.OAuth
  alias ServiceRadarWebNG.OAuth.Pkce
  alias ServiceRadarWebNG.OAuth.Server

  @moduletag :web_ng_shared_fixture_db

  @redirect "http://127.0.0.1:43721/callback"
  @iss "https://idp.example.com"

  setup do
    RateLimiter.clear(:oauth_authorization_code, "127.0.0.1")
    previous = Application.get_env(:serviceradar_web_ng, :mcp_enabled, false)
    Application.put_env(:serviceradar_web_ng, :mcp_enabled, true)

    on_exit(fn ->
      Application.put_env(:serviceradar_web_ng, :mcp_enabled, previous)
      RateLimiter.clear(:oauth_authorization_code, "127.0.0.1")
    end)

    %{user: admin_user_fixture()}
  end

  test "a skipped consent page for a used request is refused, and a click still approves it", %{user: user} do
    verifier = OAuth.random_token()
    request = request(Pkce.challenge_s256(verifier))
    {:ok, grant, url} = Server.complete_authorization(user, request, sso("sid-a", "synthetic-remembered-a"))
    assert exchange(code(url), verifier)

    bound = grant_binding(grant)
    codes = codes_for(user, request)
    later_login = sso("sid-b", "synthetic-remembered-b")

    assert Server.complete_authorization(user, request, later_login, consent: :remembered) ==
             {:error, :already_completed}

    assert codes_for(user, request) == codes
    assert grant_binding(grant) == bound

    assert {:ok, _grant, url} = Server.complete_authorization(user, request, later_login)
    assert code(url)
    assert codes_for(user, request) == codes + 1
    assert grant_binding(grant).idp_refresh_token == "synthetic-remembered-b"
  end

  test "a skipped consent page without an active grant is refused, and a click creates one", %{user: user} do
    request = request(Pkce.challenge_s256(OAuth.random_token()))

    {:ok, revoked, _url} =
      Server.complete_authorization(
        user,
        request(Pkce.challenge_s256(OAuth.random_token())),
        sso("sid-a", "synthetic-revoked-a")
      )

    assert :ok = Server.revoke_grant(revoked)
    later_login = sso("sid-b", "synthetic-revoked-b")

    assert Server.complete_authorization(user, request, later_login, consent: :remembered) ==
             {:error, :consent_required}

    assert {:ok, nil} =
             McpOAuthGrant.active_for(user.id, "serviceradar-mcp", actor: system_actor(), not_found_error?: false)

    assert codes_for(user, request) == 0

    assert {:ok, grant, _url} = Server.complete_authorization(user, request, later_login)
    assert grant.id != revoked.id
    assert grant_binding(grant).idp_refresh_token == "synthetic-revoked-b"
    assert codes_for(user, request) == 1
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

  defp sso(sid, token), do: %{auth_method: :oidc, idp_iss: @iss, idp_sid: sid, idp_refresh_token: token}

  defp code(url), do: url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query() |> Map.fetch!("code")

  defp grant_binding(grant) do
    grant.id
    |> McpOAuthGrant.get_by_id!(actor: system_actor())
    |> Map.take([:auth_method, :idp_iss, :idp_sid, :idp_refresh_token, :revoked_at])
  end

  defp codes_for(user, request) do
    McpOAuthCode
    |> Ash.read!(actor: system_actor())
    |> Enum.count(&(&1.user_id == user.id and &1.code_challenge == request["code_challenge"]))
  end
end
