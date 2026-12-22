defmodule ServiceRadarWebNGWeb.OAuthRevokeAuditRouteDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import ServiceRadarWebNGWeb.MobileOAuthHelpers

  alias ServiceRadar.Security.Events
  alias ServiceRadar.Security.SecurityEvent
  alias ServiceRadarWebNG.OAuth.Server

  @moduletag :web_ng_shared_fixture_db

  setup do
    %{user: viewer_user_fixture()}
  end

  test "a grant ended through the revocation endpoint is audited under that endpoint", %{user: user} do
    {grant, tokens} = sign_in(user, installation())

    conn = post(build_conn(), "/oauth/revoke", %{"client_id" => client_id(), "token" => tokens.refresh_token})

    assert response(conn, 200) == ""
    assert revocation_routes(grant) == ["/oauth/revoke"]
  end

  test "a grant ended through the server keeps the default route", %{user: user} do
    {grant, _tokens} = sign_in(user, installation())

    assert :ok = Server.revoke_grant(grant)
    assert revocation_routes(grant) == ["/oauth/token"]
  end

  defp revocation_routes(grant) do
    Events.flush()

    SecurityEvent
    |> Ash.read!(actor: system_actor(), authorize?: false)
    |> Enum.filter(&(&1.kind == :oauth_grant_revoked and &1.details["grant_id"] == grant.id))
    |> Enum.map(& &1.route)
  end
end
