defmodule ServiceRadarWebNGWeb.Settings.DeviceGroupsLiveTest do
  @moduledoc """
  Settings -> Device Groups: the device group tree (create, rename, move,
  delete with its refusals) and device group grant management, driven through
  the page's own events.

  Tree cases run in the sandbox. The grant case is unboxed because the grant
  boundary owns its transaction; it deletes its rows on exit.
  """

  # Device group writes flush the shared RBAC cache, so stay serial.
  use ServiceRadarWebNGWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias ServiceRadar.Identity.DeviceGroupGrant
  alias ServiceRadar.Identity.UserGroup
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceGroup
  alias ServiceRadarWebNG.AshTestHelpers
  alias ServiceRadarWebNG.Repo

  require Ash.Query

  @moduletag :web_ng_shared_fixture_db

  @route "/settings/auth/device-groups"

  setup %{conn: conn} do
    marker = "dgl-#{System.unique_integer([:positive])}"
    admin = AshTestHelpers.admin_user_fixture()
    %{conn: log_in_user(conn, admin), marker: marker, system: AshTestHelpers.system_actor()}
  end

  test "a user without settings.rbac.manage cannot open the page" do
    viewer = AshTestHelpers.viewer_user_fixture()
    conn = log_in_user(Phoenix.ConnTest.build_conn(), viewer)

    assert {:error, {kind, %{to: "/settings/profile"}}} = live(conn, @route)
    assert kind in [:redirect, :live_redirect]
  end

  test "creates, renames and moves groups", %{conn: conn, marker: marker, system: system} do
    parent = group!(system, "#{marker}-region", nil)
    {:ok, view, _html} = live(conn, @route)

    view
    |> form("#device-group-create-form", group: %{name: "#{marker}-site", parent_id: parent.id})
    |> render_submit()

    site = group_named!(system, "#{marker}-site")
    assert site.parent_id == parent.id
    assert render(view) =~ "#{marker}-region / #{marker}-site"

    render_click(view, "edit_group", %{"id" => site.id})
    assert has_element?(view, "#device-group-create-form #group_name")
    assert has_element?(view, "#device-group-edit-form #edit_group_name")
    refute has_element?(view, "#device-group-edit-form #group_name")

    view
    |> form("#device-group-edit-form", group: %{name: "#{marker}-renamed", parent_id: ""})
    |> render_submit()

    moved = Ash.get!(DeviceGroup, site.id, actor: system)
    assert moved.name == "#{marker}-renamed"
    assert is_nil(moved.parent_id)
  end

  test "refuses to move a group under its own descendant", %{conn: conn, marker: marker, system: system} do
    parent = group!(system, "#{marker}-parent", nil)
    child = group!(system, "#{marker}-child", parent.id)
    {:ok, view, _html} = live(conn, @route)

    render_click(view, "edit_group", %{"id" => parent.id})

    html =
      view
      |> element("#device-group-edit-form")
      |> render_submit(%{"group" => %{"name" => parent.name, "parent_id" => child.id}})

    assert html =~ "cannot be the group itself or one of its descendants"
    assert is_nil(Ash.get!(DeviceGroup, parent.id, actor: system).parent_id)
  end

  test "refuses to delete a group with members or children, deletes an empty leaf", %{
    conn: conn,
    marker: marker,
    system: system
  } do
    with_members = group!(system, "#{marker}-members", nil)
    with_children = group!(system, "#{marker}-children", nil)
    leaf = group!(system, "#{marker}-leaf", with_children.id)
    device = AshTestHelpers.device_fixture(%{hostname: "#{marker}.example.com"})

    {:ok, _} =
      Device
      |> Ash.ActionInput.for_action(
        :assign_to_group,
        %{device_uids: [device.uid], add_group_ids: [with_members.id]},
        actor: system
      )
      |> Ash.run_action()

    {:ok, view, _html} = live(conn, @route)

    assert render_click(view, "delete_group", %{"id" => with_members.id}) =~
             "still has member devices"

    assert render_click(view, "delete_group", %{"id" => with_children.id}) =~
             "still has child groups"

    render_click(view, "edit_group", %{"id" => leaf.id})
    assert has_element?(view, "#device-group-edit-form")
    render_click(view, "delete_group", %{"id" => leaf.id})
    refute has_element?(view, "#device-group-edit-form")

    assert {:ok, _} = Ash.get(DeviceGroup, with_members.id, actor: system)
    assert {:ok, _} = Ash.get(DeviceGroup, with_children.id, actor: system)
    assert {:error, _} = Ash.get(DeviceGroup, leaf.id, actor: system)
  end

  @tag sandbox: :unboxed
  test "creates, replaces and removes a grant", %{conn: conn, marker: marker, system: system} do
    on_exit(fn -> cleanup!(marker) end)

    device_group = group!(system, "#{marker}-site", nil)
    {:ok, user_group} = UserGroup.create_group(%{name: "#{marker}-group"}, actor: system)
    {:ok, view, _html} = live(conn, @route)

    submit_grant(view, user_group.id, device_group.id, ["devices.update"])
    assert [grant] = grants_for(user_group.id, system)
    assert grant.permissions == ["devices.update"]
    assert has_element?(view, "#device-group-grant-#{grant.id}")

    # Saving the same pair again replaces the permissions rather than adding a row.
    submit_grant(view, user_group.id, device_group.id, ["devices.cameras.view"])
    assert [%{id: same_id, permissions: ["devices.cameras.view"]}] = grants_for(user_group.id, system)
    assert same_id == grant.id

    render_click(view, "delete_grant", %{"id" => grant.id})
    assert grants_for(user_group.id, system) == []
    refute has_element?(view, "#device-group-grant-#{grant.id}")
  end

  defp submit_grant(view, user_group_id, device_group_id, permissions) do
    view
    |> element("#device-group-grant-form")
    |> render_submit(%{
      "grant" => %{
        "user_group_id" => user_group_id,
        "device_group_id" => device_group_id,
        "permissions" => permissions
      }
    })
  end

  defp grants_for(user_group_id, system) do
    DeviceGroupGrant
    |> Ash.Query.filter(user_group_id == ^user_group_id)
    |> Ash.read!(actor: system)
  end

  defp group!(system, name, parent_id) do
    DeviceGroup
    |> Ash.Changeset.for_create(:create, %{name: name, parent_id: parent_id}, actor: system)
    |> Ash.create!()
  end

  defp group_named!(system, name) do
    DeviceGroup
    |> Ash.Query.filter(name == ^name)
    |> Ash.read_one!(actor: system)
  end

  # Grants cascade from both of their groups.
  defp cleanup!(marker) do
    groups = from(g in "user_groups", prefix: "platform", where: like(g.name, ^"#{marker}-%"))
    sites = from(d in "device_groups", prefix: "platform", where: like(d.name, ^"#{marker}-%"))

    Repo.delete_all(groups)
    Repo.delete_all(sites)

    refute Repo.exists?(groups)
    refute Repo.exists?(sites)
  end
end
