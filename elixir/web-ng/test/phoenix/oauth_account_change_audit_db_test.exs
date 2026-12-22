defmodule ServiceRadarWebNGWeb.OAuthAccountChangeAuditDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import ServiceRadarWebNGWeb.MobileOAuthHelpers

  alias ServiceRadar.Security.Events
  alias ServiceRadar.Security.SecurityEvent

  @moduletag :web_ng_shared_fixture_db

  test "an administrator setting another user's password is recorded as the actor" do
    admin = admin_user_fixture()
    user = viewer_user_fixture()
    {grant, _tokens} = sign_in(user, installation())

    user
    |> Ash.Changeset.for_update(:admin_set_password, %{password: "test_password_789!"}, actor: admin)
    |> Ash.update!()

    assert [event] = revocations(grant)
    assert event.actor_id == to_string(admin.id)
    assert event.details["user_id"] == to_string(user.id)
    assert event.details["reason"] == "admin_set_password"
  end

  test "a change without an actor is attributed to the affected user" do
    user = viewer_user_fixture()
    {grant, _tokens} = sign_in(user, installation())

    user
    |> Ash.Changeset.for_update(:admin_set_password, %{password: "test_password_789!"})
    |> Ash.update!(authorize?: false)

    assert [event] = revocations(grant)
    assert event.actor_id == to_string(user.id)
    assert event.details["user_id"] == to_string(user.id)
  end

  defp revocations(grant) do
    Events.flush()

    SecurityEvent
    |> Ash.read!(actor: system_actor(), authorize?: false)
    |> Enum.filter(&(&1.kind == :oauth_grant_revoked and &1.details["grant_id"] == grant.id))
  end
end
