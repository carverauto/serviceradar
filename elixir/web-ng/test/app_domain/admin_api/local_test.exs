defmodule ServiceRadarWebNG.AdminApi.LocalTest do
  use ServiceRadarWebNG.DataCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  alias Phoenix.Socket.Broadcast
  alias ServiceRadar.Identity.RoleProfile
  alias ServiceRadar.Identity.User
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.AdminApi.Local
  alias ServiceRadarWebNG.Auth.Guardian

  @moduletag :web_ng_shared_fixture_db

  setup do
    %{scope: Scope.for_user(admin_user_fixture())}
  end

  @tag :web_ng_shared_fixture_db
  test "deactivate_user ends the user's sessions", %{scope: scope} do
    user = viewer_user_fixture()
    assert {:ok, token, _claims} = Guardian.create_access_token(user)
    issued_before = DateTime.shift(DateTime.utc_now(), minute: -1)
    ServiceRadarWebNGWeb.Endpoint.subscribe("users_sessions:#{user.id}")

    assert {:ok, %User{status: :inactive}} = Local.deactivate_user(scope, user.id)

    assert_receive %Broadcast{event: "disconnect"}

    assert {:error, _revoked} =
             ServiceRadarWebNG.Auth.TokenRevocation.check_user_revoked(user.id, issued_before)

    # The next authenticated browser request with the pre-deactivation token
    # is unauthenticated: run the actual session request plug with the old
    # token in the session and assert the request resolves to no user with
    # the session token cleared.
    request_conn =
      :get
      |> Plug.Test.conn("/")
      |> Map.replace!(
        :secret_key_base,
        ServiceRadarWebNGWeb.Endpoint.config(:secret_key_base)
      )
      |> Plug.Test.init_test_session(%{})
      |> Plug.Conn.put_session("user_token", token)
      |> ServiceRadarWebNGWeb.UserAuth.fetch_current_scope_for_user([])

    assert request_conn.assigns.current_scope.user == nil
    assert Plug.Conn.get_session(request_conn, "user_token") == nil

    assert {:ok, %User{status: :active} = reactivated} = Local.reactivate_user(scope, user.id)
    assert {:error, :user_revoked} = Guardian.verify_token(token, token_type: "access")

    wait_until_next_unix_second()
    assert {:ok, fresh_token, _fresh_claims} = Guardian.create_access_token(reactivated)
    assert {:ok, _fresh_user, _claims} = Guardian.verify_token(fresh_token, token_type: "access")
  end

  test "taking local sign-in from an account has its open sockets asked again", %{scope: scope} do
    user = viewer_user_fixture()
    ServiceRadarWebNGWeb.Endpoint.subscribe("users_sessions:#{user.id}")

    assert {:ok, %User{local_login_enabled: true}} = Local.set_user_local_login(scope, user.id, true)
    refute_received %Broadcast{}

    assert {:ok, %User{local_login_enabled: false}} = Local.set_user_local_login(scope, user.id, false)
    assert_receive %Broadcast{event: "disconnect", payload: payload}

    # Their sign-ins have not ended: one through SSO goes on.
    assert payload == %{}
  end

  test "update_user rolls back earlier changes when a later update fails", %{scope: scope} do
    user = viewer_user_fixture()

    assert {:error, _reason} =
             Local.update_user(scope, user.id, %{
               "role" => :admin,
               "role_profile_id" => Ecto.UUID.generate()
             })

    assert {:ok, reloaded} = Ash.get(User, user.id, scope: scope)
    assert reloaded.role == :viewer
    assert is_nil(reloaded.role_profile_id)
  end

  test "update_user clears an explicitly provided nil role_profile_id", %{scope: scope} do
    user = viewer_user_fixture()
    profile = role_profile_fixture()

    assert {:ok, updated} =
             Local.update_user(scope, user.id, %{
               "role_profile_id" => profile.id
             })

    assert updated.role_profile_id == profile.id

    assert {:ok, cleared} =
             Local.update_user(scope, user.id, %{
               "role_profile_id" => nil
             })

    assert is_nil(cleared.role_profile_id)
  end

  test "list_users accepts integer limits safely", %{scope: scope} do
    _user_one = viewer_user_fixture(%{email: "viewer-one@example.com"})
    _user_two = viewer_user_fixture(%{email: "viewer-two@example.com"})

    assert {:ok, users} = Local.list_users(scope, %{"limit" => 1})
    assert length(users) == 1
  end

  # JWT `iat` is whole seconds. A token minted in the same second as the
  # deactivation marker is still before `revoked_before`.
  defp wait_until_next_unix_second do
    start = System.system_time(:second)
    Process.sleep(1_100)
    if System.system_time(:second) == start, do: Process.sleep(1_000)
  end

  defp role_profile_fixture do
    unique = System.unique_integer([:positive])

    RoleProfile
    |> Ash.Changeset.for_create(
      :create,
      %{
        name: "Support #{unique}",
        description: "Role profile for admin API tests",
        permissions: ["settings.auth.manage"]
      },
      actor: system_actor(),
      context: %{privilege_boundary_owned: true}
    )
    |> Ash.create!()
  end
end
