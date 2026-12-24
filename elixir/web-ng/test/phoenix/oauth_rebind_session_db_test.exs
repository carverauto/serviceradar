defmodule ServiceRadarWebNGWeb.OAuthRebindSessionDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  alias ServiceRadar.Identity.McpOAuthGrant
  alias ServiceRadarWebNG.OAuth
  alias ServiceRadarWebNG.OAuth.Grants
  alias ServiceRadarWebNG.OAuth.Pkce
  alias ServiceRadarWebNG.OAuth.Server

  @moduletag :web_ng_shared_fixture_db

  @iss "https://idp.example.com"

  setup do
    previous = Application.get_env(:serviceradar_web_ng, :mcp_enabled, false)
    Application.put_env(:serviceradar_web_ng, :mcp_enabled, true)
    on_exit(fn -> Application.put_env(:serviceradar_web_ng, :mcp_enabled, previous) end)

    %{user: admin_user_fixture()}
  end

  # The shared MCP grant keeps an IdP token and a running check for the session
  # it is bound to. Neither may follow it to another session.
  test "moving to another IdP session without a token drops the old token and lease", %{user: user} do
    grant = authorize(user, sso("sid-a", "synthetic-token-a"))
    assert {:ok, {:leased, _}} = Grants.lease_idp_check(grant.id)

    authorize(user, sso("sid-b", nil))

    moved = reload(grant)
    assert moved.idp_sid == "sid-b"
    assert moved.idp_refresh_token == nil
    assert moved.idp_check_until == nil
  end

  test "a password authorization ends the SSO grant and gets one without its binding", %{user: user} do
    earlier = authorize(user, sso("sid-a", "synthetic-token-p"))

    grant = authorize(user, %{auth_method: :password})

    assert reload(earlier).revoked_at
    assert grant.auth_method == :password
    assert {grant.idp_iss, grant.idp_sid, grant.idp_refresh_token} == {nil, nil, nil}
  end

  test "authorizing again in the same session without a token keeps the token and lease", %{user: user} do
    grant = authorize(user, sso("sid-a", "synthetic-token-s"))
    assert {:ok, {:leased, leased}} = Grants.lease_idp_check(grant.id)

    authorize(user, sso("sid-a", nil))

    kept = reload(grant)
    assert kept.idp_refresh_token == "synthetic-token-s"
    assert kept.idp_check_until == leased.idp_check_until
  end

  defp authorize(user, idp) do
    request = %{
      "client_id" => "serviceradar-mcp",
      "redirect_uri" => "http://127.0.0.1:43721/callback",
      "code_challenge" => Pkce.challenge_s256(OAuth.random_token()),
      "scope" => "mcp read",
      "state" => "state-1"
    }

    {:ok, grant, _url} = Server.complete_authorization(user, request, idp)
    grant
  end

  defp sso(sid, token), do: %{auth_method: :oidc, idp_iss: @iss, idp_sid: sid, idp_refresh_token: token}

  defp reload(grant), do: McpOAuthGrant.get_by_id!(grant.id, actor: system_actor())
end
