defmodule ServiceRadarWebNGWeb.OAuthRevokeAccessTokenDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog
  import ServiceRadarWebNGWeb.MobileOAuthHelpers

  alias Guardian.Token.Jwt
  alias ServiceRadarWebNG.Auth.Guardian

  @moduletag :web_ng_shared_fixture_db

  setup do
    %{user: viewer_user_fixture()}
  end

  # Revocation needs the signed token and its grant, not the user. A user that
  # no longer resolves must not turn the request into a 200 that revoked nothing.
  test "revoking an access token ends the grant even when its user no longer resolves", %{user: user} do
    {grant, tokens} = sign_in(user, installation())
    user_id = user.id

    ServiceRadar.Repo.update_all(
      from(u in {"ng_users", ServiceRadar.Identity.User}, where: u.id == ^user_id, update: [set: [status: "inactive"]]),
      []
    )

    conn = post(build_conn(), "/oauth/revoke", %{"client_id" => client_id(), "token" => tokens.access_token})

    assert response(conn, 200) == ""
    assert reload(grant).revoked_at
  end

  # The database refuses a NUL in the token's ID, so its revocation cannot be read.
  test "an access token whose revocation cannot be read is answered with 503, not 200", %{user: user} do
    {_grant, tokens} = sign_in(user, installation())
    {:ok, claims} = Guardian.decode_and_verify(tokens.access_token, %{}, token_type: "api")
    {:ok, token} = Jwt.create_token(Guardian, Map.put(claims, "jti", "unreadable\0"))

    capture_log(fn ->
      conn = post(build_conn(), "/oauth/revoke", %{"client_id" => client_id(), "token" => token})
      assert %{"error" => "temporarily_unavailable"} = json_response(conn, 503)
    end)
  end
end
