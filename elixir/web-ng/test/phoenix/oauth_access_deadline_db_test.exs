defmodule ServiceRadarWebNGWeb.OAuthAccessDeadlineDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import Ecto.Query, only: [from: 2]
  import ServiceRadarWebNGWeb.MobileOAuthHelpers

  alias ServiceRadar.Identity.McpOAuthGrant
  alias ServiceRadarWebNG.Auth.Guardian

  @moduletag :web_ng_shared_fixture_db

  # The mobile client's absolute limit for a password sign-in.
  @absolute_seconds 90 * 24 * 60 * 60

  setup do
    %{user: viewer_user_fixture()}
  end

  # A refresh just before the absolute limit must not hand out an access token
  # that outlives the sign-in.
  test "an access token issued near the absolute limit ends with the sign-in", %{user: user} do
    {grant, tokens} = sign_in(user, installation())
    deadline = DateTime.shift(DateTime.utc_now(), minute: 1)
    age(grant, DateTime.shift(deadline, second: -@absolute_seconds))

    assert {:ok, refreshed} = refresh(tokens.refresh_token)

    assert refreshed.expires_in <= 60
    {:ok, claims} = Guardian.decode_and_verify(refreshed.access_token)
    assert claims["exp"] <= DateTime.to_unix(deadline)
    assert claims["exp"] - refreshed.expires_in >= claims["iat"]

    [usable] =
      grant.id
      |> ServiceRadar.Identity.McpOAuthRefreshToken.list_by_grant!(actor: system_actor())
      |> Enum.filter(&is_nil(&1.revoked_at))

    refute DateTime.after?(usable.expires_at, DateTime.shift(deadline, second: 1))
  end

  test "an access token far from the absolute limit keeps the usual hour", %{user: user} do
    {_grant, tokens} = sign_in(user, installation())

    assert tokens.expires_in == 3600
  end

  defp age(grant, inserted_at) do
    id = grant.id

    ServiceRadar.Repo.update_all(
      from(g in {"mcp_oauth_grants", McpOAuthGrant}, where: g.id == ^id, update: [set: [inserted_at: ^inserted_at]]),
      []
    )
  end
end
