defmodule ServiceRadarWebNGWeb.Api.UserGroupControllerTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import Ecto.Query

  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Identity.RoleProfile
  alias ServiceRadar.Identity.User
  alias ServiceRadar.Identity.UserGroup
  alias ServiceRadarWebNG.Auth.Guardian
  alias ServiceRadarWebNG.Repo

  @moduletag :web_ng_shared_fixture_db
  @moduletag sandbox: :unboxed

  setup do
    marker = "ug-api-#{System.unique_integer([:positive])}"
    previous = Application.get_env(:serviceradar_web_ng, :api_auth, [])
    Application.put_env(:serviceradar_web_ng, :api_auth, Keyword.put(previous, :api_keys, ["static-ug-key"]))

    on_exit(fn ->
      Application.put_env(:serviceradar_web_ng, :api_auth, previous)
      cleanup!(marker)
    end)

    %{marker: marker}
  end

  test "static API keys and read-only OAuth tokens cannot create or mutate user groups", %{marker: marker} do
    admin = admin_user_fixture()

    assert build_conn()
           |> put_req_header("x-api-key", "static-ug-key")
           |> get(~p"/api/admin/user-groups")
           |> json_response(401)

    {:ok, read_token, _} = Guardian.create_api_token(admin, scopes: ["read"])

    assert build_conn()
           |> put_req_header("authorization", "Bearer #{read_token}")
           |> post(~p"/api/admin/user-groups", %{"name" => "#{marker}-denied"})
           |> json_response(403)
           |> Access.get("error") == "insufficient_scope"
  end

  test "operator with view only lists groups and receives 403 on mutations", %{marker: marker} do
    operator = operator_user_fixture()
    viewer = viewer_user_fixture()
    {:ok, group} = UserGroup.create_group(%{name: "#{marker}-existing"}, actor: system_actor())

    op_conn = log_in_api_user(build_conn(), operator)
    resp = op_conn |> get(~p"/api/admin/user-groups") |> json_response(200)
    assert Enum.any?(resp["groups"], &(&1["id"] == group.id))

    assert op_conn |> post(~p"/api/admin/user-groups", %{"name" => "#{marker}-nope"}) |> json_response(403)

    assert op_conn
           |> put(~p"/api/admin/user-groups/#{group.id}/homepage", %{"choice" => "overview"})
           |> json_response(403)

    assert op_conn
           |> patch(~p"/api/admin/user-groups/#{group.id}", %{"name" => "#{marker}-renamed"})
           |> json_response(403)

    assert op_conn |> delete(~p"/api/admin/user-groups/#{group.id}") |> json_response(403)

    assert build_conn() |> log_in_api_user(viewer) |> get(~p"/api/admin/user-groups") |> json_response(403)
  end

  test "admin manages user groups, members, and group homepages", %{marker: marker} do
    admin = admin_user_fixture()
    member = viewer_user_fixture()
    conn = log_in_api_user(build_conn(), admin)

    created =
      conn
      |> post(~p"/api/admin/user-groups", %{"name" => "#{marker}-ops", "description" => "Ops team"})
      |> json_response(201)

    group_id = created["id"]
    assert created["name"] == "#{marker}-ops"

    added =
      conn
      |> post(~p"/api/admin/user-groups/#{group_id}/members", %{
        "user_id" => member.id,
        "role" => "manager"
      })
      |> json_response(200)

    assert added["group_id"] == group_id
    assert added["user_id"] == member.id
    assert added["role"] == "manager"

    homepage =
      conn
      |> put(~p"/api/admin/user-groups/#{group_id}/homepage", %{
        "choice" => "dashboards_index",
        "priority" => 10
      })
      |> json_response(200)

    assert homepage["homepage_choice"] == "dashboards_index"
    assert homepage["homepage_priority"] == 10

    assert %{"details" => [%{"field" => "choice"}]} =
             conn
             |> put(~p"/api/admin/user-groups/#{group_id}/homepage", %{"choice" => "invalid:target"})
             |> json_response(422)

    assert %{"details" => [%{"field" => "choice"}]} =
             conn
             |> put(~p"/api/admin/user-groups/#{group_id}/homepage", %{"choice" => "authored:#{Ecto.UUID.generate()}"})
             |> json_response(422)

    assert %{"details" => [%{"field" => "choice"}]} =
             conn
             |> put(~p"/api/admin/user-groups/#{group_id}/homepage", %{"homepage" => %{"kind" => "overview"}})
             |> json_response(422)

    removed =
      conn
      |> delete(~p"/api/admin/user-groups/#{group_id}/members/#{member.id}")
      |> json_response(200)

    assert removed == %{"status" => "deleted", "id" => added["id"]}

    renamed =
      conn
      |> patch(~p"/api/admin/user-groups/#{group_id}", %{"name" => "#{marker}-ops-renamed"})
      |> json_response(200)

    assert renamed["name"] == "#{marker}-ops-renamed"
    assert renamed["description"] == "Ops team"

    assert conn
           |> patch(~p"/api/admin/user-groups/#{group_id}", %{"name" => 42})
           |> json_response(422)

    assert conn
           |> delete(~p"/api/admin/user-groups/#{group_id}")
           |> json_response(200) == %{"status" => "deleted", "id" => group_id}

    refute Repo.exists?(from(g in "user_groups", prefix: "platform", where: g.id == type(^group_id, :binary_id)))

    assert conn |> delete(~p"/api/admin/user-groups/#{group_id}") |> json_response(404)
  end

  test "identity.user_groups.manage alone sets a group homepage", %{marker: marker} do
    manager = manage_only_user(marker, ["identity.user_groups.manage"])
    {:ok, group} = UserGroup.create_group(%{name: "#{marker}-manage-only"}, actor: system_actor())

    updated =
      build_conn()
      |> log_in_api_user(manager)
      |> put(~p"/api/admin/user-groups/#{group.id}/homepage", %{"choice" => "overview"})
      |> json_response(200)

    assert updated["homepage_choice"] == "overview"
  end

  defp manage_only_user(marker, permissions) do
    system = system_actor()

    profile =
      RoleProfile
      |> Ash.Changeset.for_create(
        :create,
        %{name: "#{marker}-profile", permissions: permissions},
        actor: system,
        context: %{privilege_boundary_owned: true}
      )
      |> Ash.create!()

    {:ok, updated} = User.update_role_profile(viewer_user_fixture(), %{role_profile_id: profile.id}, actor: system)
    RBAC.invalidate_user_cache(updated.id)
    RBAC.clear_process_cache()
    updated
  end

  defp cleanup!(marker) do
    groups = from(g in "user_groups", prefix: "platform", where: like(g.name, ^"#{marker}-%"))
    Repo.delete_all(groups)
    Repo.delete_all(from(p in "role_profiles", prefix: "platform", where: p.name == ^"#{marker}-profile"))
  end
end
