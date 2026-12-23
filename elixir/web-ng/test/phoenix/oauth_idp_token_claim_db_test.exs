defmodule ServiceRadarWebNGWeb.OAuthIdpTokenClaimDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import ServiceRadarWebNGWeb.MobileOAuthHelpers

  alias ServiceRadar.Identity.OAuthIdpTokenClaim

  @moduletag :web_ng_shared_fixture_db

  @sso %{auth_method: :oidc, idp_iss: "https://idp.example.com", idp_sid: "sid-claim"}
  @day 24 * 60 * 60

  setup do
    %{user: viewer_user_fixture()}
  end

  # Two authorization requests from one browser can both read the login's IdP
  # token from the cookie before either response clears it.
  test "a login's IdP refresh token reaches one grant only", %{user: user} do
    idp = Map.put(@sso, :idp_refresh_token, "synthetic-login-token")

    {first, _} = sign_in(user, installation(), idp)
    {second, second_tokens} = sign_in(user, installation(), idp)

    assert reload(first).idp_refresh_token == "synthetic-login-token"
    assert reload(second).idp_refresh_token == nil

    # The second sign-in continues as an SSO sign-in that cannot be re-checked.
    assert {:ok, refreshed} = refresh(second_tokens.refresh_token)
    assert is_binary(refreshed.refresh_token)
    assert expires_within?(second, @day)
  end

  test "the claim stores a SHA-256 digest of the token, not the token", %{user: user} do
    sign_in(user, installation(), Map.put(@sso, :idp_refresh_token, "synthetic-digest-token"))

    digest = :sha256 |> :crypto.hash("synthetic-digest-token") |> Base.encode16(case: :lower)

    assert {:ok, %OAuthIdpTokenClaim{}} = Ash.get(OAuthIdpTokenClaim, digest, actor: system_actor())
    assert {:error, _} = Ash.get(OAuthIdpTokenClaim, "synthetic-digest-token", actor: system_actor())
  end

  defp expires_within?(grant, seconds) do
    limit = DateTime.shift(grant.inserted_at, second: seconds + 5)

    grant.id
    |> ServiceRadar.Identity.McpOAuthRefreshToken.list_by_grant!(actor: system_actor())
    |> Enum.all?(&DateTime.before?(&1.expires_at, limit))
  end
end
