defmodule ServiceRadarWebNGWeb.Api.RbacGrantControllerTest do
  use ServiceRadarWebNGWeb.ConnCase, async: false
  use ServiceRadarWebNG.AshTestHelpers

  import Ecto.Query

  alias ServiceRadar.Dashboards.AuthoredDashboard
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Identity.RBAC.Catalog
  alias ServiceRadar.Identity.RoleProfile
  alias ServiceRadar.Identity.User
  alias ServiceRadar.Identity.UserGroup
  alias ServiceRadarWebNG.Dashboards.GroupAccess
  alias ServiceRadarWebNG.Repo

  @moduletag :web_ng_shared_fixture_db
  @moduletag sandbox: :unboxed

  setup do
    marker = "rbac-grant-#{System.unique_integer([:positive])}"
    system = system_actor()

    on_exit(fn -> cleanup!(marker) end)

    {:ok, group} = UserGroup.create_group(%{name: "#{marker}-group"}, actor: system)

    profile =
      RoleProfile
      |> Ash.Changeset.for_create(
        :create,
        %{name: "#{marker}-profile", permissions: ["devices.view"]},
        actor: system,
        context: %{privilege_boundary_owned: true}
      )
      |> Ash.create!()

    owner = admin_user_fixture()

    dashboard =
      AuthoredDashboard
      |> Ash.Changeset.for_create(
        :create,
        %{
          title: "#{marker} Dashboard",
          dashboard_ref: Enum.random(1_000_000..9_999_999),
          slug: "#{marker}-dash",
          visibility: :private
        },
        actor: owner
      )
      |> Ash.create!()

    %{marker: marker, group: group, profile: profile, dashboard: dashboard}
  end

  test "admin assigns and clears group role profile and manages dashboard audience grants", ctx do
    admin = admin_user_fixture()
    conn = log_in_api_user(build_conn(), admin)

    assigned =
      conn
      |> put(~p"/api/admin/user-groups/#{ctx.group.id}/role-profile", %{
        "role_profile_id" => ctx.profile.id
      })
      |> json_response(200)

    assert assigned["role_profile_id"] == ctx.profile.id

    cleared =
      conn
      |> delete(~p"/api/admin/user-groups/#{ctx.group.id}/role-profile")
      |> json_response(200)

    assert is_nil(cleared["role_profile_id"])

    granted =
      conn
      |> post(~p"/api/admin/user-groups/#{ctx.group.id}/dashboard-grants", %{
        "source" => "authored",
        "target_id" => ctx.dashboard.id
      })
      |> json_response(200)

    assert granted["target_id"] == ctx.dashboard.id
    assert granted["access"] == "view"
    assert granted["visibility"] == "shared"

    assert %{"access" => "view"} = find_listed_dashboard(conn, ctx.group.id, ctx.dashboard.id)

    assert conn
           |> get(~p"/api/admin/user-groups/#{ctx.group.id}/dashboard-grants")
           |> json_response(400)
           |> Access.get("error") == "invalid_source"

    for target_id <- ["not-a-uuid", "abcdefghijklmnop", ""] do
      assert conn
             |> post(~p"/api/admin/user-groups/#{ctx.group.id}/dashboard-grants", %{
               "source" => "authored",
               "target_id" => target_id
             })
             |> json_response(400)
             |> Access.get("error") == "invalid_target_id"
    end

    for cursor <- ["after[]=abc", "before[]=abc", "after=", "before=", "after=a&before=b"] do
      assert conn
             |> get("/api/admin/user-groups/#{ctx.group.id}/dashboard-grants?source=authored&#{cursor}")
             |> json_response(400)
             |> Access.get("error") == "invalid_cursor"
    end

    revoked =
      conn
      |> delete(~p"/api/admin/user-groups/#{ctx.group.id}/dashboard-grants/#{ctx.dashboard.id}?source=authored")
      |> json_response(200)

    assert revoked["status"] == "revoked"
    assert revoked["changed"] == true

    again =
      conn
      |> delete(~p"/api/admin/user-groups/#{ctx.group.id}/dashboard-grants/#{ctx.dashboard.id}?source=authored")
      |> json_response(200)

    assert again["status"] == "unchanged"
    assert again["changed"] == false

    assert {:ok, _} =
             GroupAccess.set_group_access(
               %{user: admin},
               {:policy_editor, :authored},
               ctx.dashboard.id,
               ctx.group.id,
               :edit
             )

    assert conn
           |> delete(~p"/api/admin/user-groups/#{ctx.group.id}/dashboard-grants/#{ctx.dashboard.id}?source=authored")
           |> json_response(409)
           |> Access.get("error") == "grant_not_revocable"

    assert %{"access" => "edit"} = find_listed_dashboard(conn, ctx.group.id, ctx.dashboard.id)
  end

  test "enforces settings.rbac.manage and dashboard share permissions", ctx do
    operator = operator_user_fixture()

    assert build_conn()
           |> log_in_api_user(operator)
           |> put(~p"/api/admin/user-groups/#{ctx.group.id}/role-profile", %{
             "role_profile_id" => ctx.profile.id
           })
           |> json_response(403)

    # Profile with settings.rbac.manage ONLY (no analytics.dashboards.share)
    rbac_only_user = user_with_permissions(viewer_user_fixture(), ["settings.rbac.manage"], ctx.marker)
    rbac_conn = log_in_api_user(build_conn(), rbac_only_user)

    assert rbac_conn
           |> get(~p"/api/admin/user-groups/#{ctx.group.id}/dashboard-grants?source=authored")
           |> json_response(403)

    assert rbac_conn
           |> post(~p"/api/admin/user-groups/#{ctx.group.id}/dashboard-grants", %{
             "source" => "authored",
             "target_id" => ctx.dashboard.id
           })
           |> json_response(403)
  end

  defp user_with_permissions(user, permissions, marker) do
    system = system_actor()

    profile =
      RoleProfile
      |> Ash.Changeset.for_create(
        :create,
        %{name: "#{marker}-rbac-#{System.unique_integer([:positive])}", permissions: permissions},
        actor: system,
        context: %{privilege_boundary_owned: true}
      )
      |> Ash.create!()

    {:ok, updated} = User.update_role_profile(user, %{role_profile_id: profile.id}, actor: system)
    RBAC.invalidate_user_cache(updated.id)
    RBAC.clear_process_cache()
    updated
  end

  defp find_listed_dashboard(conn, group_id, target_id, cursor \\ nil) do
    query = if cursor, do: "source=authored&after=#{URI.encode_www_form(cursor)}", else: "source=authored"
    page = conn |> get("/api/admin/user-groups/#{group_id}/dashboard-grants?#{query}") |> json_response(200)

    case {Enum.find(page["dashboards"], &(&1["target_id"] == target_id)), page} do
      {nil, %{"more" => true, "after" => next}} when is_binary(next) ->
        find_listed_dashboard(conn, group_id, target_id, next)

      {row, _page} ->
        row
    end
  end

  defp cleanup!(marker) do
    dashboard_ids =
      from(d in "authored_dashboards", prefix: "platform", where: like(d.slug, ^"#{marker}-%"), select: d.id)

    Repo.delete_all(
      from(v in "authored_dashboard_versions", prefix: "platform", where: v.version_source_id in subquery(dashboard_ids))
    )

    Repo.delete_all(from(d in "authored_dashboards", prefix: "platform", where: like(d.slug, ^"#{marker}-%")))
    Repo.delete_all(from(g in "user_groups", prefix: "platform", where: like(g.name, ^"#{marker}-%")))
    Repo.delete_all(from(p in "role_profiles", prefix: "platform", where: like(p.name, ^"#{marker}-%")))
  end
end
