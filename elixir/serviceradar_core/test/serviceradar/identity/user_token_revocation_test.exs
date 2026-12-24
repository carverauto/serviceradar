defmodule ServiceRadar.Identity.UserTokenRevocationTest do
  use ExUnit.Case, async: true

  alias Ash.Resource.Info
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.Changes.HashPassword
  alias ServiceRadar.Identity.Changes.RevokeOAuthGrants
  alias ServiceRadar.Identity.Changes.RevokeUserTokens
  alias ServiceRadar.Identity.RevokedToken
  alias ServiceRadar.Identity.User

  test "a user's marker refuses what was issued until now, for longer than any token lives" do
    user_id = Ecto.UUID.generate()
    before = DateTime.utc_now()
    marker = marker(%{user_id: user_id, reason: "password_changed"})

    assert marker.valid?
    assert marker.attributes.jti == RevokedToken.user_marker_jti(user_id)
    refute DateTime.before?(marker.attributes.revoked_before, before)

    assert DateTime.diff(marker.attributes.expires_at, marker.attributes.revoked_before, :day) >=
             366
  end

  test "a marker names its user" do
    refute marker(%{reason: "password_changed"}).valid?
  end

  test "every action that sets the password of an existing account ends its sign-ins" do
    setters =
      for %{type: :update} = action <- Info.actions(User),
          HashPassword in changes(action),
          do: action

    assert :change_password in Enum.map(setters, & &1.name)
    assert :admin_set_password in Enum.map(setters, & &1.name)

    for action <- setters, change <- [RevokeOAuthGrants, RevokeUserTokens] do
      assert change in changes(action), "expected #{action.name} to run #{inspect(change)}"
    end
  end

  defp marker(attrs) do
    Ash.Changeset.for_create(RevokedToken, :revoke_user, attrs, actor: SystemActor.system(:test))
  end

  defp changes(action), do: for(%{change: {module, _opts}} <- action.changes, do: module)
end
