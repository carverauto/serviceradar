defmodule ServiceRadarWebNGWeb.Api.McpSessionControllerTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import ServiceRadarWebNGWeb.MobileOAuthHelpers

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.McpOAuthGrant
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Identity.RBAC.Catalog
  alias ServiceRadar.Identity.RoleProfile
  alias ServiceRadar.Identity.User
  alias ServiceRadarWebNG.Auth.Guardian

  @moduletag :web_ng_shared_fixture_db

  setup do
    previous = Application.get_env(:serviceradar_web_ng, :api_auth, [])
    Application.put_env(:serviceradar_web_ng, :api_auth, Keyword.put(previous, :api_keys, ["static-mcp-test-key"]))
    on_exit(fn -> Application.put_env(:serviceradar_web_ng, :api_auth, previous) end)
    :ok
  end

  test "rejects typ: api OAuth tokens (including admin/mcp) and static API keys" do
    admin = admin_user_fixture()
    grant = mcp_grant(admin)

    # The token-scope gate runs before the interactive-session gate: a scope
    # that cannot perform the method is refused as insufficient_scope, and one
    # that can is still refused because the bearer is not an interactive session.
    for {scopes, get_error, delete_error} <- [
          {["admin"], "forbidden", "forbidden"},
          {["write"], "forbidden", "forbidden"},
          {["read"], "forbidden", "insufficient_scope"},
          {["mcp"], "insufficient_scope", "insufficient_scope"}
        ] do
      {:ok, api_token, _} = Guardian.create_api_token(admin, scopes: scopes)

      assert build_conn()
             |> put_req_header("authorization", "Bearer #{api_token}")
             |> get(~p"/api/v1/mcp-sessions")
             |> json_response(403)
             |> Access.get("error") == get_error

      assert build_conn()
             |> put_req_header("authorization", "Bearer #{api_token}")
             |> delete(~p"/api/v1/mcp-sessions/#{grant.id}")
             |> json_response(403)
             |> Access.get("error") == delete_error
    end

    assert is_nil(reload(grant).revoked_at)

    assert build_conn()
           |> put_req_header("x-api-key", "static-mcp-test-key")
           |> get(~p"/api/v1/mcp-sessions")
           |> json_response(401)
  end

  test "interactive user lists and revokes only own MCP grants, never mobile grants" do
    user = viewer_user_fixture()
    other = viewer_user_fixture()
    admin = admin_user_fixture()

    own = mcp_grant(user)
    theirs = mcp_grant(other)
    {mobile, _} = sign_in(user, installation())

    conn = log_in_user(build_conn(), user)

    list_resp = conn |> get(~p"/api/v1/mcp-sessions") |> json_response(200)
    assert is_boolean(list_resp["mcp_enabled"])
    assert Enum.map(list_resp["sessions"], & &1["id"]) == [own.id]
    refute Map.has_key?(hd(list_resp["sessions"]), "idp_refresh_token")

    # Even an admin cannot revoke another user's MCP grant via self-service endpoint.
    assert build_conn()
           |> log_in_user(admin)
           |> delete(~p"/api/v1/mcp-sessions/#{own.id}")
           |> json_response(403)

    assert conn |> delete(~p"/api/v1/mcp-sessions/#{theirs.id}") |> json_response(403)
    assert conn |> delete(~p"/api/v1/mcp-sessions/#{mobile.id}") |> json_response(404)

    revoked = conn |> delete(~p"/api/v1/mcp-sessions/#{own.id}") |> json_response(200)
    assert revoked["status"] == "revoked"
    assert reload(own).revoked_at
    refute reload(mobile).revoked_at
  end

  test "caller without settings.mcp.manage receives 403" do
    user = without_mcp_permission(viewer_user_fixture())
    conn = log_in_user(build_conn(), user)

    assert conn |> get(~p"/api/v1/mcp-sessions") |> json_response(403)
  end

  defp mcp_grant(user) do
    McpOAuthGrant.create!(
      %{
        user_id: user.id,
        client_id: "serviceradar-mcp",
        scope: "mcp read",
        auth_method: :password,
        idp_refresh_token: "secret-idp-token-never-exposed"
      },
      actor: SystemActor.system(:mcp_session_controller_test)
    )
  end

  defp without_mcp_permission(user) do
    actor = SystemActor.system(:mcp_session_controller_test)
    permissions = :viewer |> Catalog.permissions_for_role() |> MapSet.delete("settings.mcp.manage") |> Enum.sort()

    profile =
      RoleProfile
      |> Ash.Changeset.for_create(
        :create,
        %{name: "no-mcp-#{System.unique_integer([:positive])}", permissions: permissions},
        actor: actor,
        context: %{privilege_boundary_owned: true}
      )
      |> Ash.create!()

    {:ok, updated} = User.update_role_profile(user, %{role_profile_id: profile.id}, actor: actor)
    RBAC.invalidate_user_cache(updated.id)
    RBAC.clear_process_cache()
    updated
  end
end
