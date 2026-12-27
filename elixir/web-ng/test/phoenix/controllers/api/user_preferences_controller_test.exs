defmodule ServiceRadarWebNGWeb.Api.UserPreferencesControllerTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Identity.RBAC.Catalog
  alias ServiceRadar.Identity.RoleProfile
  alias ServiceRadar.Identity.User
  alias ServiceRadarWebNG.AccountsFixtures
  alias ServiceRadarWebNG.Auth.Guardian
  alias ServiceRadarWebNG.Auth.TokenRevocation
  alias ServiceRadarWebNGWeb.UserAuth

  @moduletag :web_ng_shared_fixture_db

  test "rejects typ: api OAuth tokens (even admin) and static API keys" do
    admin = admin_user_fixture()
    {:ok, api_token, _} = Guardian.create_api_token(admin, scopes: ["admin"])

    for {method, path, body} <- [
          {:get, ~p"/api/v1/user/preferences", nil},
          {:patch, ~p"/api/v1/user/preferences", %{"timezone" => "America/Chicago"}},
          {:put, ~p"/api/v1/user/email", %{"email" => "other@example.com", "current_password" => "x"}},
          {:put, ~p"/api/v1/user/password", %{"password" => "new_password_1234"}}
        ] do
      conn = put_req_header(build_conn(), "authorization", "Bearer #{api_token}")
      resp = dispatch_request(conn, method, path, body)
      assert resp.status == 403
    end

    assert build_conn()
           |> put_req_header("x-api-key", "static-key")
           |> get(~p"/api/v1/user/preferences")
           |> json_response(401)
  end

  test "interactive user reads and updates own timezone and homepage preferences" do
    user = AccountsFixtures.user_with_password_fixture()
    conn = log_in_user(build_conn(), user)

    prefs = conn |> get(~p"/api/v1/user/preferences") |> json_response(200)
    assert prefs["id"] == user.id
    assert prefs["timezone"] == "Etc/UTC"

    updated =
      conn
      |> patch(~p"/api/v1/user/preferences", %{
        "timezone" => "America/Chicago",
        "homepage_choice" => "dashboards_index"
      })
      |> json_response(200)

    assert updated["timezone"] == "America/Chicago"
    assert updated["homepage_choice"] == "dashboards_index"
    assert updated["resolved_homepage_path"] == "/dashboards"

    assert conn
           |> patch(~p"/api/v1/user/preferences", %{"timezone" => "Not/A_Zone"})
           |> json_response(422)

    # Atomic validation: invalid homepage fails 422 without persisting timezone
    assert %{"details" => [%{"field" => "homepage_choice"}]} =
             conn
             |> patch(~p"/api/v1/user/preferences", %{
               "timezone" => "America/Los_Angeles",
               "homepage_choice" => "invalid_choice"
             })
             |> json_response(422)

    assert %{"details" => [%{"field" => "homepage_choice"}]} =
             conn
             |> patch(~p"/api/v1/user/preferences", %{
               "timezone" => "America/Los_Angeles",
               "homepage_choice" => "authored:#{Ecto.UUID.generate()}"
             })
             |> json_response(422)

    persisted = conn |> get(~p"/api/v1/user/preferences") |> json_response(200)
    assert persisted["timezone"] == "America/Chicago"
    assert persisted["homepage_choice"] == "dashboards_index"
  end

  test "update_email requires sudo mode, current_password, and rejects IdP-managed users" do
    password = AccountsFixtures.valid_user_password()
    user = AccountsFixtures.user_with_password_fixture(%{password: password})

    # Without sudo mode -> 403 sudo_mode_required
    assert build_conn()
           |> log_in_user(user)
           |> put(~p"/api/v1/user/email", %{
             "email" => "updated-#{System.unique_integer([:positive])}@example.com",
             "current_password" => password
           })
           |> json_response(403)
           |> Access.get("error") == "sudo_mode_required"

    # Wrong current_password -> 422
    sudo_conn = build_conn() |> log_in_user(user) |> put_sudo_mode()

    assert sudo_conn
           |> put(~p"/api/v1/user/email", %{
             "email" => "updated-#{System.unique_integer([:positive])}@example.com",
             "current_password" => "wrong-password-123"
           })
           |> json_response(422)

    new_email = "updated-#{System.unique_integer([:positive])}@example.com"

    ok =
      sudo_conn
      |> put(~p"/api/v1/user/email", %{"email" => new_email, "current_password" => password})
      |> json_response(200)

    assert ok["email"] == new_email

    # IdP-managed user cannot update email
    {:ok, idp_user} =
      User
      |> Ash.Changeset.for_create(
        :provision_sso_user,
        %{email: "sso-#{System.unique_integer([:positive])}@example.com", external_id: "idp-sub-1", provider: :oidc},
        actor: system_actor()
      )
      |> Ash.create()

    claims = %{"service_radar_auth_method" => "oidc", "iss" => "https://idp.example.com"}

    {:ok, idp_conn} =
      build_conn()
      |> init_test_session(%{})
      |> UserAuth.put_user_session(idp_user, %{identity_claims: claims})

    assert idp_conn
           |> put(~p"/api/v1/user/email", %{"email" => "blocked@example.com", "current_password" => "x"})
           |> json_response(403)
           |> Access.get("error") == "idp_managed_identity"
  end

  test "update_password requires sudo mode, settings.password.manage, non-IdP, and revokes all user sessions" do
    old_password = AccountsFixtures.valid_user_password()
    new_password = "new_secure_password_2026!"
    user = AccountsFixtures.user_with_password_fixture(%{password: old_password})
    issued_before = DateTime.shift(DateTime.utc_now(), minute: -1)

    # Missing sudo mode
    assert build_conn()
           |> log_in_user(user)
           |> put(~p"/api/v1/user/password", %{
             "current_password" => old_password,
             "password" => new_password,
             "password_confirmation" => new_password
           })
           |> json_response(403)
           |> Access.get("error") == "sudo_mode_required"

    # Missing settings.password.manage
    no_pw_user = without_password_permission(user)

    assert build_conn()
           |> log_in_user(no_pw_user)
           |> put_sudo_mode()
           |> put(~p"/api/v1/user/password", %{
             "current_password" => old_password,
             "password" => new_password,
             "password_confirmation" => new_password
           })
           |> json_response(403)

    # Restore role profile so settings.password.manage is held
    {:ok, restored} = User.update_role_profile(no_pw_user, %{role_profile_id: nil}, actor: system_actor())
    RBAC.invalidate_user_cache(restored.id)
    RBAC.clear_process_cache()

    resp =
      build_conn()
      |> log_in_user(restored)
      |> put_sudo_mode()
      |> put(~p"/api/v1/user/password", %{
        "current_password" => old_password,
        "password" => new_password,
        "password_confirmation" => new_password
      })
      |> json_response(200)

    assert resp == %{"status" => "password_updated", "sessions_revoked" => true}
    assert {:error, :user_revoked} = TokenRevocation.check_user_revoked(restored.id, issued_before)
  end

  defp dispatch_request(conn, :get, path, _body), do: get(conn, path)
  defp dispatch_request(conn, :patch, path, body), do: patch(conn, path, body)
  defp dispatch_request(conn, :put, path, body), do: put(conn, path, body)

  defp put_sudo_mode(conn) do
    Plug.Conn.put_session(conn, "sudo_authenticated_at", DateTime.to_unix(DateTime.utc_now()))
  end

  defp without_password_permission(user) do
    permissions = :viewer |> Catalog.permissions_for_role() |> MapSet.delete("settings.password.manage") |> Enum.sort()

    profile =
      RoleProfile
      |> Ash.Changeset.for_create(
        :create,
        %{name: "no-pw-#{System.unique_integer([:positive])}", permissions: permissions},
        actor: system_actor(),
        context: %{privilege_boundary_owned: true}
      )
      |> Ash.create!()

    {:ok, updated} = User.update_role_profile(user, %{role_profile_id: profile.id}, actor: system_actor())
    RBAC.invalidate_user_cache(updated.id)
    RBAC.clear_process_cache()
    updated
  end
end
