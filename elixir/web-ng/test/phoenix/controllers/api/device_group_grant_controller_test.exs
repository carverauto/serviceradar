defmodule ServiceRadarWebNGWeb.Api.DeviceGroupGrantControllerTest do
  @moduledoc """
  `/api/admin/device-group-grants`: CRUD for holders of `settings.rbac.manage`,
  403 for everyone else, and rejection of keys a grant may not confer.

  Unboxed: writes go through the grant boundary, which owns its transaction.
  Every row is deleted on exit (grants cascade from their groups; fixture users
  delete themselves).
  """

  use ServiceRadarWebNGWeb.ConnCase, async: false

  import Ecto.Query

  alias ServiceRadar.Identity.DeviceGroupGrant
  alias ServiceRadar.Identity.UserGroup
  alias ServiceRadar.Inventory.DeviceGroup
  alias ServiceRadarWebNG.AshTestHelpers
  alias ServiceRadarWebNG.Repo

  require Ash.Query

  @moduletag :web_ng_shared_fixture_db
  @moduletag sandbox: :unboxed

  setup do
    marker = "dgg-api-#{System.unique_integer([:positive])}"
    system = AshTestHelpers.system_actor()
    on_exit(fn -> cleanup!(marker) end)

    {:ok, user_group} = UserGroup.create_group(%{name: "#{marker}-group"}, actor: system)

    device_group =
      DeviceGroup
      |> Ash.Changeset.for_create(:create, %{name: "#{marker}-site"}, actor: system)
      |> Ash.create!()

    %{system: system, user_group: user_group, device_group: device_group}
  end

  test "an RBAC manager creates, lists, replaces and deletes a grant", ctx do
    conn = log_in_user(ctx.conn, AshTestHelpers.admin_user_fixture())

    conn =
      post(conn, ~p"/api/admin/device-group-grants", %{
        "user_group_id" => ctx.user_group.id,
        "device_group_id" => ctx.device_group.id,
        "permissions" => ["devices.update"]
      })

    assert %{"id" => id, "permissions" => ["devices.update"]} = json_response(conn, 201)

    listed =
      conn
      |> recycle()
      |> get(~p"/api/admin/device-group-grants?#{%{user_group_id: ctx.user_group.id}}")
      |> json_response(200)

    assert Enum.map(listed, & &1["id"]) == [id]

    conn =
      conn
      |> recycle()
      |> patch(~p"/api/admin/device-group-grants/#{id}", %{"permissions" => ["devices.cameras.view"]})

    assert %{"permissions" => ["devices.cameras.view"]} = json_response(conn, 200)
    assert grant_permissions(id, ctx.system) == ["devices.cameras.view"]

    conn = conn |> recycle() |> delete(~p"/api/admin/device-group-grants/#{id}")
    assert %{"status" => "deleted"} = json_response(conn, 200)
    assert grant_permissions(id, ctx.system) == nil
  end

  # The key rules are owned by the core validation; this guards their HTTP
  # mapping: one key a grant may not confer rejects the whole request with 422.
  test "a key a grant may not confer is rejected and nothing is stored", ctx do
    conn = log_in_user(ctx.conn, AshTestHelpers.admin_user_fixture())

    conn =
      post(conn, ~p"/api/admin/device-group-grants", %{
        "user_group_id" => ctx.user_group.id,
        "device_group_id" => ctx.device_group.id,
        "permissions" => ["devices.update", "devices.groups.assign"]
      })

    assert json_response(conn, 422)
    assert grants_for(ctx.user_group.id, ctx.system) == []
  end

  test "a caller without settings.rbac.manage gets 403 on every endpoint", ctx do
    conn = log_in_user(ctx.conn, AshTestHelpers.operator_user_fixture())

    grant =
      DeviceGroupGrant
      |> Ash.Changeset.for_create(
        :create,
        %{
          user_group_id: ctx.user_group.id,
          device_group_id: ctx.device_group.id,
          permissions: ["devices.update"]
        },
        actor: ctx.system,
        context: %{privilege_boundary_owned: true}
      )
      |> Ash.create!()

    assert conn |> get(~p"/api/admin/device-group-grants") |> json_response(403)

    assert conn
           |> recycle()
           |> post(~p"/api/admin/device-group-grants", %{
             "user_group_id" => ctx.user_group.id,
             "device_group_id" => ctx.device_group.id,
             "permissions" => ["devices.cameras.view"]
           })
           |> json_response(403)

    assert conn
           |> recycle()
           |> patch(~p"/api/admin/device-group-grants/#{grant.id}", %{"permissions" => ["devices.cameras.view"]})
           |> json_response(403)

    assert conn |> recycle() |> delete(~p"/api/admin/device-group-grants/#{grant.id}") |> json_response(403)
    assert grant_permissions(grant.id, ctx.system) == ["devices.update"]
  end

  defp grants_for(user_group_id, system) do
    DeviceGroupGrant
    |> Ash.Query.filter(user_group_id == ^user_group_id)
    |> Ash.read!(actor: system)
  end

  defp grant_permissions(id, system) do
    case DeviceGroupGrant |> Ash.Query.filter(id == ^id) |> Ash.read_one!(actor: system) do
      nil -> nil
      grant -> grant.permissions
    end
  end

  defp cleanup!(marker) do
    groups = from(g in "user_groups", prefix: "platform", where: like(g.name, ^"#{marker}-%"))
    sites = from(d in "device_groups", prefix: "platform", where: like(d.name, ^"#{marker}-%"))

    Repo.delete_all(groups)
    Repo.delete_all(sites)

    refute Repo.exists?(groups)
    refute Repo.exists?(sites)
  end
end
