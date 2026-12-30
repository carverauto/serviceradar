defmodule ServiceRadarWebNGWeb.Api.MobileDeviceControllerTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import ServiceRadarWebNGWeb.MobileOAuthHelpers

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.McpOAuthGrant
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Identity.RoleProfile
  alias ServiceRadar.Identity.User
  alias ServiceRadar.Security.Events
  alias ServiceRadar.Security.SecurityEvent
  alias ServiceRadarWebNG.Auth.Guardian

  @moduletag :web_ng_shared_fixture_db

  test "rejects typ: api OAuth tokens (including mobile and admin) and static API keys" do
    admin = admin_user_fixture()
    {mobile, tokens} = sign_in(admin, installation())

    for token <- [tokens.access_token, api_token(admin, ["admin"]), api_token(admin, ["read"])] do
      assert build_conn()
             |> put_req_header("authorization", "Bearer #{token}")
             |> get(~p"/api/v1/mobile-devices/setup")
             |> json_response(403)

      assert build_conn()
             |> put_req_header("authorization", "Bearer #{token}")
             |> get(~p"/api/v1/mobile-devices")
             |> json_response(403)

      assert build_conn()
             |> put_req_header("authorization", "Bearer #{token}")
             |> delete(~p"/api/v1/mobile-devices/#{mobile.id}")
             |> json_response(403)
    end

    assert build_conn() |> get(~p"/api/v1/mobile-devices/setup") |> json_response(401)

    assert build_conn()
           |> put_req_header("x-api-key", "static-key")
           |> get(~p"/api/v1/mobile-devices/setup")
           |> json_response(401)

    assert build_conn()
           |> put_req_header("x-api-key", "static-key")
           |> get(~p"/api/v1/mobile-devices")
           |> json_response(401)
  end

  test "user lists and revokes own devices and cannot request view=all or revoke another user's device" do
    user = viewer_user_fixture()
    other = viewer_user_fixture()

    {own, own_tokens} = sign_in(user, installation(device_name: "Own Phone"))
    {theirs, _} = sign_in(other, installation(device_name: "Other Phone"))
    mcp = mcp_grant(user)

    conn = log_in_user(build_conn(), user)

    resp = conn |> get(~p"/api/v1/mobile-devices") |> json_response(200)
    assert resp["view"] == "mine"
    assert Enum.map(resp["devices"], & &1["id"]) == [own.id]

    assert conn |> get(~p"/api/v1/mobile-devices?view=all") |> json_response(403)
    assert conn |> delete(~p"/api/v1/mobile-devices/#{theirs.id}") |> json_response(404)
    assert conn |> delete(~p"/api/v1/mobile-devices/#{mcp.id}") |> json_response(404)

    revoked = conn |> delete(~p"/api/v1/mobile-devices/#{own.id}") |> json_response(200)
    assert revoked["status"] == "revoked"
    assert reload(own).revoked_at
    assert refresh(own_tokens.refresh_token) == {:error, :invalid_grant}
  end

  test "admin with settings.auth.manage lists view=all and revokes another user's device" do
    admin = admin_user_fixture()
    other = viewer_user_fixture()
    {theirs, tokens} = sign_in(other, installation(device_name: "Target Phone"))

    conn = log_in_user(build_conn(), admin)

    resp = conn |> get(~p"/api/v1/mobile-devices?view=all&page=1") |> json_response(200)
    assert resp["view"] == "all"

    assert conn |> get("/api/v1/mobile-devices?view=") |> json_response(400) |> Access.get("error") == "invalid_view"
    assert conn |> get("/api/v1/mobile-devices?page=") |> json_response(400) |> Access.get("error") == "invalid_page"
    assert Enum.any?(resp["devices"], &(&1["id"] == theirs.id and &1["user_email"] == to_string(other.email)))

    revoked = conn |> delete(~p"/api/v1/mobile-devices/#{theirs.id}") |> json_response(200)
    assert revoked["status"] == "revoked"
    assert reload(theirs).revoked_at
    assert refresh(tokens.refresh_token) == {:error, :invalid_grant}

    Events.flush()

    events = Ash.read!(SecurityEvent, actor: SystemActor.system(:mobile_device_controller_test))
    revocation = Enum.find(events, &(&1.details["grant_id"] == theirs.id and &1.actor_id == to_string(admin.id)))
    assert revocation.route == "/api/v1/mobile-devices"
  end

  test "admin whose role profile lacks settings.auth.manage cannot revoke another user's device" do
    admin = restricted_admin(["settings.mcp.manage"])
    other = viewer_user_fixture()
    {theirs, tokens} = sign_in(other, installation(device_name: "Protected Phone"))
    {own, _} = sign_in(admin, installation(device_name: "Admin Phone"))

    conn = log_in_user(build_conn(), admin)

    assert conn |> get(~p"/api/v1/mobile-devices?view=all") |> json_response(403)
    assert conn |> delete(~p"/api/v1/mobile-devices/#{theirs.id}") |> json_response(404)
    assert is_nil(reload(theirs).revoked_at)
    assert {:ok, _} = refresh(tokens.refresh_token)

    assert conn |> delete(~p"/api/v1/mobile-devices/#{own.id}") |> json_response(200)
  end

  defp restricted_admin(permissions) do
    system = SystemActor.system(:mobile_device_controller_test)
    admin = admin_user_fixture()

    profile =
      RoleProfile
      |> Ash.Changeset.for_create(
        :create,
        %{name: "mobile-restricted-#{System.unique_integer([:positive])}", permissions: permissions},
        actor: system,
        context: %{privilege_boundary_owned: true}
      )
      |> Ash.create!()

    {:ok, updated} = User.update_role_profile(admin, %{role_profile_id: profile.id}, actor: system)
    RBAC.invalidate_user_cache(updated.id)
    RBAC.clear_process_cache()
    updated
  end

  defp api_token(user, scopes) do
    {:ok, token, _} = Guardian.create_api_token(user, scopes: scopes)
    token
  end

  defp mcp_grant(user) do
    McpOAuthGrant.create!(
      %{user_id: user.id, client_id: "serviceradar-mcp", scope: "mcp read", auth_method: :password},
      actor: SystemActor.system(:mobile_device_controller_test)
    )
  end
end
