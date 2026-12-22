defmodule ServiceRadarWebNGWeb.OAuthAccessLastSecondDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import Ecto.Query, only: [from: 2]
  import ServiceRadarWebNGWeb.MobileOAuthHelpers

  alias ServiceRadar.Identity.McpOAuthGrant

  @moduletag :web_ng_shared_fixture_db

  # The mobile client's absolute limit for a password sign-in.
  @absolute_seconds 90 * 24 * 60 * 60

  # With less than a whole second left the sign-in is over, which is the
  # client's answer to act on, not a temporary outage to retry.
  test "a refresh with no whole second left before the absolute limit is refused" do
    user = viewer_user_fixture()
    {grant, tokens} = sign_in(user, installation())
    deadline = DateTime.add(DateTime.utc_now(), 600, :millisecond)
    age(grant, DateTime.shift(deadline, second: -@absolute_seconds))

    assert refresh(tokens.refresh_token) == {:error, :invalid_grant}
    refute reload(grant).revoked_at
    assert usable_refresh_tokens(grant) == 1
  end

  defp age(grant, inserted_at) do
    id = grant.id

    ServiceRadar.Repo.update_all(
      from(g in {"mcp_oauth_grants", McpOAuthGrant}, where: g.id == ^id, update: [set: [inserted_at: ^inserted_at]]),
      []
    )
  end
end
