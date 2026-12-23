defmodule ServiceRadarWebNGWeb.OAuthRevokeSpentTokensDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import ServiceRadarWebNGWeb.MobileOAuthHelpers

  alias ServiceRadar.Identity.McpOAuthRefreshToken
  alias ServiceRadarWebNG.OAuth.Grants

  @moduletag :web_ng_shared_fixture_db

  setup do
    %{user: viewer_user_fixture()}
  end

  # Ending a sign-in revokes what is still usable. A token spent earlier keeps
  # the time it was spent, which the retry window and the audit trail rely on.
  test "ending a grant revokes its live token and leaves spent ones as they were", %{user: user} do
    {grant, first} = sign_in(user, installation())
    {:ok, second} = refresh(first.refresh_token)
    {:ok, _third} = refresh(second.refresh_token)
    spent = revoked_at_by_id(grant)

    assert map_size(spent) == 2
    assert :ok = Grants.revoke(grant)

    after_end = tokens(grant)
    assert Enum.all?(after_end, & &1.revoked_at)
    assert Map.take(revoked_at_by_id(grant), Map.keys(spent)) == spent
  end

  test "ending a family revokes its live token and leaves spent ones as they were", %{user: user} do
    {grant, first} = sign_in(user, installation())
    {:ok, _second} = refresh(first.refresh_token)
    spent = revoked_at_by_id(grant)
    [%{family_id: family_id} | _] = tokens(grant)

    assert map_size(spent) == 1
    assert :ok = Grants.revoke_tokens(family_id: family_id)

    assert Enum.all?(tokens(grant), & &1.revoked_at)
    assert Map.take(revoked_at_by_id(grant), Map.keys(spent)) == spent
    refute reload(grant).revoked_at
  end

  defp tokens(grant), do: McpOAuthRefreshToken.list_by_grant!(grant.id, actor: system_actor())

  defp revoked_at_by_id(grant) do
    for %{revoked_at: %DateTime{} = at, id: id} <- tokens(grant), into: %{}, do: {id, at}
  end
end
