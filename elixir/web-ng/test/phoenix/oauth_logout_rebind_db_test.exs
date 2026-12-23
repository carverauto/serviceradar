defmodule ServiceRadarWebNGWeb.OAuthLogoutRebindDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  alias ServiceRadar.Identity.McpOAuthGrant
  alias ServiceRadarWebNG.OAuth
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

  # The shared MCP grant moves to the IdP session of each new authorization. A
  # logout of the session it has left must not end it.
  test "logging out of an IdP session the grant has left keeps the grant", %{user: user} do
    grant = authorize(user, "sid-old")
    assert authorize(user, "sid-new").id == grant.id

    assert Server.revoke_by_idp_sid(@iss, "sid-old") == :ok
    refute reload(grant).revoked_at

    assert Server.revoke_by_idp_sid(@iss, "sid-new") == :ok
    assert reload(grant).revoked_at
  end

  test "a logout for another issuer keeps the grant", %{user: user} do
    grant = authorize(user, "sid-shared")

    assert Server.revoke_by_idp_sid("https://other-idp.example.com", "sid-shared") == :ok
    refute reload(grant).revoked_at
  end

  defp authorize(user, sid) do
    request = %{
      "client_id" => "serviceradar-mcp",
      "redirect_uri" => "http://127.0.0.1:43721/callback",
      "code_challenge" => Pkce.challenge_s256(OAuth.random_token()),
      "scope" => "mcp read",
      "state" => "state-1"
    }

    {:ok, grant, _url} =
      Server.complete_authorization(user, request, %{auth_method: :oidc, idp_iss: @iss, idp_sid: sid})

    grant
  end

  defp reload(grant), do: McpOAuthGrant.get_by_id!(grant.id, actor: system_actor())
end
