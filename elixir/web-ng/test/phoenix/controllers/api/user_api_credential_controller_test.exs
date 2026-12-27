defmodule ServiceRadarWebNGWeb.Api.UserApiCredentialControllerTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  alias ServiceRadar.Identity.OAuthClient
  alias ServiceRadar.Identity.OAuthClient.Credentials
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Identity.RBAC.Catalog
  alias ServiceRadar.Identity.RoleProfile
  alias ServiceRadar.Identity.User
  alias ServiceRadarWebNG.Auth.Guardian

  @moduletag :web_ng_shared_fixture_db

  test "rejects typ: api OAuth tokens (even admin) and static API keys" do
    admin = admin_user_fixture()
    {:ok, api_token, _} = Guardian.create_api_token(admin, scopes: ["admin"])

    for {method, path, body} <- [
          {:get, ~p"/api/v1/user/api-credentials", nil},
          {:post, ~p"/api/v1/user/api-credentials", %{"name" => "Blocked", "scopes" => ["read"]}},
          {:get, ~p"/api/v1/user/docs-search-credentials", nil},
          {:post, ~p"/api/v1/user/docs-search-credentials", %{"name" => "Blocked Docs"}}
        ] do
      conn = put_req_header(build_conn(), "authorization", "Bearer #{api_token}")
      resp = if method == :get, do: get(conn, path), else: post(conn, path, body)
      assert resp.status == 403
    end

    assert build_conn()
           |> put_req_header("x-api-key", "static-key")
           |> get(~p"/api/v1/user/api-credentials")
           |> json_response(401)
  end

  test "interactive user creates, lists, revokes, and deletes own personal OAuth clients" do
    user = viewer_user_fixture()
    other = viewer_user_fixture()
    admin = admin_user_fixture()

    {:ok, other_client, _} =
      Credentials.create_client(other.id, name: "Other Client", scopes: ["read"], actor: other)

    # Without sudo mode -> 403 sudo_mode_required on create
    assert build_conn()
           |> log_in_user(user)
           |> post(~p"/api/v1/user/api-credentials", %{"name" => "No Sudo", "scopes" => ["read"]})
           |> json_response(403)
           |> Access.get("error") == "sudo_mode_required"

    conn = build_conn() |> log_in_user(user) |> put_sudo_mode()

    created =
      conn
      |> post(~p"/api/v1/user/api-credentials", %{
        "name" => "Synthetic CLI Client",
        "description" => "Synthetic API test",
        "scopes" => ["read", "write"]
      })
      |> json_response(201)

    assert is_binary(created["client_secret"])
    assert String.starts_with?(created["client_secret"], "sr_")
    client_id = created["client"]["id"]

    # GET never returns client_secret
    listed = conn |> get(~p"/api/v1/user/api-credentials") |> json_response(200)
    assert Enum.any?(listed["clients"], &(&1["id"] == client_id and not Map.has_key?(&1, "client_secret")))

    # Strict self-only: even admin cannot revoke/delete another user's client here
    assert build_conn()
           |> log_in_user(admin)
           |> put_sudo_mode()
           |> post(~p"/api/v1/user/api-credentials/#{other_client.id}/revoke")
           |> json_response(404)

    assert build_conn()
           |> log_in_user(admin)
           |> put_sudo_mode()
           |> delete(~p"/api/v1/user/api-credentials/#{other_client.id}")
           |> json_response(404)

    # Separate revoke vs delete: revoke disables but retains record; delete destroys record
    revoked =
      conn
      |> post(~p"/api/v1/user/api-credentials/#{client_id}/revoke")
      |> json_response(200)

    assert revoked["status"] == "revoked"
    assert revoked["enabled"] == false

    assert conn
           |> get(~p"/api/v1/user/api-credentials")
           |> json_response(200)
           |> Map.fetch!("clients")
           |> Enum.any?(&(&1["id"] == client_id))

    deleted = conn |> delete(~p"/api/v1/user/api-credentials/#{client_id}") |> json_response(200)
    assert deleted["status"] == "deleted"

    # Duplicate valid scopes are deduplicated
    dedup =
      conn
      |> post(~p"/api/v1/user/api-credentials", %{
        "name" => "Dedup Client",
        "scopes" => ["read", "read"]
      })
      |> json_response(201)

    assert dedup["client"]["scopes"] == ["read"]

    # Reserved, unknown, and blank scopes are rejected with 422 validation_error
    for bad_scopes <- [["docs.search"], ["rum.session_summary"], ["unknown_scope"], ["read", ""], []] do
      resp =
        conn
        |> post(~p"/api/v1/user/api-credentials", %{
          "name" => "Invalid Scopes Client",
          "scopes" => bad_scopes
        })
        |> json_response(422)

      assert resp["error"] == "validation_error"
    end

    for body <- [
          %{"name" => "Null Scopes Client", "scopes" => nil},
          %{"name" => "Bad Description Client", "scopes" => ["read"], "description" => 42}
        ] do
      assert conn
             |> post(~p"/api/v1/user/api-credentials", body)
             |> json_response(422)
             |> Map.fetch!("error") == "validation_error"
    end

    assert conn
           |> post(~p"/api/v1/user/docs-search-credentials", %{"name" => "Bad Docs", "description" => ["x"]})
           |> json_response(422)
           |> Map.fetch!("error") == "validation_error"

    refute conn
           |> get(~p"/api/v1/user/api-credentials")
           |> json_response(200)
           |> Map.fetch!("clients")
           |> Enum.any?(&(&1["id"] == client_id))
  end

  test "interactive user creates, rotates, revokes, and deletes own docs-search credentials" do
    user = viewer_user_fixture()
    admin = admin_user_fixture()
    conn = build_conn() |> log_in_user(user) |> put_sudo_mode()

    created =
      conn
      |> post(~p"/api/v1/user/docs-search-credentials", %{"name" => "Synthetic Docs Search"})
      |> json_response(201)

    client_id = created["client"]["id"]
    assert created["client"]["scopes"] == ["docs.search"]
    assert created["client"]["secret_version"] == 1
    assert String.starts_with?(created["client_secret"], "sr_")

    rotated =
      conn
      |> post(~p"/api/v1/user/docs-search-credentials/#{client_id}/rotate")
      |> json_response(200)

    assert rotated["client"]["secret_version"] == 2
    assert rotated["client_secret"] != created["client_secret"]

    # Strict self-only even for admin
    assert build_conn()
           |> log_in_user(admin)
           |> put_sudo_mode()
           |> post(~p"/api/v1/user/docs-search-credentials/#{client_id}/revoke")
           |> json_response(404)

    revoked =
      conn
      |> post(~p"/api/v1/user/docs-search-credentials/#{client_id}/revoke")
      |> json_response(200)

    assert revoked["status"] == "revoked"

    deleted =
      conn
      |> delete(~p"/api/v1/user/docs-search-credentials/#{client_id}")
      |> json_response(200)

    assert deleted["status"] == "deleted"
    assert {:ok, nil} = OAuthClient.get_by_id(client_id, actor: system_actor(), not_found_error?: false)
  end

  test "a disabled client reports disabled even before it expires" do
    user = viewer_user_fixture()

    {:ok, client, _} =
      Credentials.create_client(user.id,
        name: "Disabled Client",
        scopes: ["read"],
        expires_at: DateTime.shift(DateTime.utc_now(), day: 30),
        actor: user
      )

    client
    |> Ash.Changeset.for_update(:disable, %{})
    |> Ash.update!(actor: system_actor())

    listed =
      build_conn()
      |> log_in_user(user)
      |> get(~p"/api/v1/user/api-credentials")
      |> json_response(200)

    assert [%{"status" => "disabled", "enabled" => false}] = Enum.filter(listed["clients"], &(&1["id"] == client.id))
  end

  test "caller missing settings.api_credentials.manage receives 403" do
    user = without_api_creds_permission(viewer_user_fixture())
    conn = build_conn() |> log_in_user(user) |> put_sudo_mode()

    assert conn |> get(~p"/api/v1/user/api-credentials") |> json_response(403)
    assert conn |> post(~p"/api/v1/user/api-credentials", %{"name" => "Denied"}) |> json_response(403)
  end

  defp put_sudo_mode(conn) do
    Plug.Conn.put_session(conn, "sudo_authenticated_at", DateTime.to_unix(DateTime.utc_now()))
  end

  defp without_api_creds_permission(user) do
    permissions =
      :viewer
      |> Catalog.permissions_for_role()
      |> MapSet.delete("settings.api_credentials.manage")
      |> Enum.sort()

    profile =
      RoleProfile
      |> Ash.Changeset.for_create(
        :create,
        %{name: "no-api-creds-#{System.unique_integer([:positive])}", permissions: permissions},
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
