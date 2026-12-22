defmodule ServiceRadarWebNGWeb.OAuthRebindFullBindingDbTest do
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

  # A browser login names every field (`IdP.from_conn/1`), so a claim it lacks
  # is a new value of nil, not a field to keep.
  test "a new login without a session ID unbinds the old one", %{user: user} do
    grant = authorize(user, login("sid-a", "synthetic-full-a"))

    authorize(user, login(nil, "synthetic-full-b"))

    moved = reload(grant)
    assert moved.idp_sid == nil
    assert moved.idp_refresh_token == "synthetic-full-b"

    assert Server.revoke_by_idp_sid(@iss, "sid-a") == :ok
    refute reload(grant).revoked_at
  end

  test "a new login without a session ID or token drops the old token and lease", %{user: user} do
    grant = authorize(user, login("sid-a", "synthetic-full-c"))
    assert {:ok, {:leased, _}} = Grants.lease_idp_check(grant.id)

    authorize(user, login(nil, nil))

    moved = reload(grant)
    assert {moved.idp_sid, moved.idp_refresh_token, moved.idp_check_until} == {nil, nil, nil}
  end

  defp login(sid, token), do: %{auth_method: :oidc, idp_iss: @iss, idp_sid: sid, idp_refresh_token: token}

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

  defp reload(grant), do: McpOAuthGrant.get_by_id!(grant.id, actor: system_actor())
end
