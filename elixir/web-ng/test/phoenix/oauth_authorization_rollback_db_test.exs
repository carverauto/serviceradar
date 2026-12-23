defmodule ServiceRadarWebNGWeb.OAuthAuthorizationRollbackDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import ServiceRadarWebNGWeb.MobileOAuthHelpers

  alias ServiceRadarWebNG.OAuth.Server

  @moduletag :web_ng_shared_fixture_db

  setup do
    %{user: viewer_user_fixture()}
  end

  # Replacing an installation's sign-in and issuing the new code are one change:
  # when the code cannot be stored, the app keeps the sign-in it has.
  test "an authorization whose code cannot be stored leaves the earlier sign-in working", %{user: user} do
    phone = installation()
    {grant, tokens} = sign_in(user, phone)

    again = installation(id: phone.id)
    broken = Map.put(again.params, "redirect_uri", nil)

    assert {:error, _} = Server.complete_authorization(user, broken, %{auth_method: :password})

    refute reload(grant).revoked_at
    assert {:ok, _} = refresh(tokens.refresh_token)
  end

  test "approving an exchanged request again is refused and changes nothing", %{user: user} do
    phone = installation()
    {grant, tokens} = sign_in(user, phone)

    assert Server.complete_authorization(user, phone.params, %{auth_method: :password}) ==
             {:error, :already_completed}

    refute reload(grant).revoked_at
    assert {:ok, _} = refresh(tokens.refresh_token)
  end
end
