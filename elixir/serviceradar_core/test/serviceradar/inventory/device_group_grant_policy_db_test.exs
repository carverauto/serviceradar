defmodule ServiceRadar.Inventory.DeviceGroupGrantPolicyDbTest do
  @moduledoc """
  Device group grants against the real `Inventory.Device` policies: what a
  scoped writer may and may not do, and that fleet-wide access is unchanged.

  Grants are written straight to the resource here, so this test refreshes the
  member's cached context itself, which is the grant boundary's job. The
  boundary's own invalidation is covered by `DeviceGroupGrantBoundaryDbTest`.
  Device group create and move invalidate on their own and are exercised
  without a manual refresh.
  """
  use ServiceRadar.DataCase, async: false

  alias Ash.Error.Forbidden
  alias Ash.Error.Invalid
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.DeviceGroupGrant
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Identity.RoleProfile
  alias ServiceRadar.Identity.RoleProfileSeeder
  alias ServiceRadar.Identity.User
  alias ServiceRadar.Identity.UserGroup
  alias ServiceRadar.Identity.UserGroupMembership
  alias ServiceRadar.Identity.Users
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceGroup
  alias ServiceRadar.Inventory.DeviceGroupMembership
  alias ServiceRadar.Inventory.DeviceGroups.Tree
  alias ServiceRadar.TestSupport

  require Ash.Query

  @moduletag :integration

  @boundary %{privilege_boundary_owned: true}

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    system = SystemActor.system(:device_group_grant_policy_db_test)
    marker = "dgg-#{System.unique_integer([:positive])}"

    site_a = group!(system, marker, nil)
    site_b = group!(system, marker, nil)
    in_a = device!(system)
    in_both = device!(system)
    in_b = device!(system)
    ungrouped = device!(system)

    assign!(system, [in_a.uid, in_both.uid], [site_a.id])
    assign!(system, [in_both.uid, in_b.uid], [site_b.id])

    writer = user!(system, marker, ["devices.view"])
    grant!(system, marker, writer, site_a, ["devices.update"])

    on_exit(&RBAC.invalidate_all_caches/0)

    {:ok,
     system: system,
     marker: marker,
     site_a: site_a,
     site_b: site_b,
     in_a: in_a,
     in_both: in_both,
     in_b: in_b,
     ungrouped: ungrouped,
     writer: writer}
  end

  test "a scoped writer updates devices in a granted group, even ones also in other groups",
       ctx do
    assert {:ok, _} = rename(ctx.in_a, ctx.writer)
    assert {:ok, _} = rename(ctx.in_both, ctx.writer)

    assert {:error, %Forbidden{}} = rename(ctx.in_b, ctx.writer)
    assert {:error, %Forbidden{}} = rename(ctx.ungrouped, ctx.writer)
    assert name_of(ctx.in_b, ctx.system) == ctx.in_b.name
  end

  test "devices.update through a grant confers no other device action", ctx do
    assert {:error, %Forbidden{}} =
             update(ctx.in_a, :soft_delete, %{deleted_reason: "scoped"}, ctx.writer)

    deleted = soft_delete!(ctx.in_a, ctx.system)
    assert {:error, %Forbidden{}} = update(deleted, :restore, %{}, ctx.writer)
    assert {:error, %Forbidden{}} = update(deleted, :gateway_restore, %{}, ctx.writer)

    assert {:error, %Forbidden{}} =
             ctx.in_both
             |> Ash.Changeset.for_destroy(:destroy, %{}, actor: ctx.writer)
             |> Ash.destroy()

    assert {:error, %Forbidden{}} =
             Device.bulk_soft_delete([ctx.in_both.uid], "scoped", actor: ctx.writer)

    assert {:error, %Forbidden{}} = assign(ctx.writer, [ctx.in_b.uid], [ctx.site_a.id], [])
    assert {:error, %Forbidden{}} = assign(ctx.writer, [ctx.in_a.uid], [], [ctx.site_a.id])
    assert member_uids(ctx.site_a, ctx.system) == Enum.sort([ctx.in_a.uid, ctx.in_both.uid])
  end

  test "a bulk :update across mixed groups changes only the granted rows", ctx do
    uids = [ctx.in_a.uid, ctx.in_both.uid, ctx.in_b.uid, ctx.ungrouped.uid]

    Device
    |> Ash.Query.filter(uid in ^uids)
    |> Ash.bulk_update(:update, %{name: "bulk-scoped"}, actor: ctx.writer, return_errors?: true)

    renamed = for d <- [ctx.in_a, ctx.in_both], do: name_of(d, ctx.system)
    untouched = for d <- [ctx.in_b, ctx.ungrouped], do: name_of(d, ctx.system)

    assert renamed == ["bulk-scoped", "bulk-scoped"]
    assert untouched == [ctx.in_b.name, ctx.ungrouped.name]
  end

  test "fleet-wide holders keep full access regardless of groups", ctx do
    operator =
      user!(ctx.system, ctx.marker, ["devices.view", "devices.update", "devices.groups.assign"])

    assert {:ok, _} = rename(ctx.ungrouped, operator)
    assert {:ok, _} = rename(ctx.in_b, operator)
    assert {:ok, %{added: 1}} = assign(operator, [ctx.ungrouped.uid], [ctx.site_b.id], [])

    assert {:ok, %{removed: 1}} = assign(operator, [ctx.ungrouped.uid], [], [ctx.site_b.id])
  end

  test "a camera-view grant does not authorize device updates", ctx do
    viewer = user!(ctx.system, ctx.marker, ["devices.view"])
    grant!(ctx.system, ctx.marker, viewer, ctx.site_b, ["devices.cameras.view"])

    assert {:error, %Forbidden{}} = rename(ctx.in_b, viewer)
    assert RBAC.granted_device_group_ids(viewer, "devices.cameras.view") == [ctx.site_b.id]
  end

  test "a parent grant covers a child created after caching; moving it out revokes", ctx do
    parent = group!(ctx.system, ctx.marker, nil)
    user = user!(ctx.system, ctx.marker, ["devices.view"])
    grant!(ctx.system, ctx.marker, user, parent, ["devices.update"])
    assert RBAC.granted_device_group_ids(user, "devices.update") == [parent.id]

    child = group!(ctx.system, ctx.marker, parent.id)
    device = device!(ctx.system)
    assign!(ctx.system, [device.uid], [child.id])
    assert {:ok, _} = rename(device, user)

    {:ok, _} =
      child
      |> Ash.Changeset.for_update(:update, %{parent_id: nil}, actor: ctx.system)
      |> Ash.update()

    assert {:error, %Forbidden{}} = rename(device, user)
  end

  test "a device group cannot move under its own descendant, or be deleted while in use", ctx do
    child = group!(ctx.system, ctx.marker, ctx.site_a.id)

    assert {:error, %Invalid{}} =
             ctx.site_a
             |> Ash.Changeset.for_update(:update, %{parent_id: child.id}, actor: ctx.system)
             |> Ash.update()

    assert {:error, %Invalid{}} = destroy_group(ctx.site_b, ctx.system)
    assert {:error, %Invalid{}} = destroy_group(ctx.site_a, ctx.system)
    assert :ok = destroy_group(child, ctx.system)
  end

  test "grants accept only scopable catalog keys", ctx do
    group = user_group!(ctx.system, ctx.marker)

    for permissions <- [["devices.delete"], ["devices.groups.assign"], ["no.such.key"], []] do
      assert {:error, %Invalid{}} =
               DeviceGroupGrant
               |> Ash.Changeset.for_create(
                 :create,
                 %{
                   user_group_id: group.id,
                   device_group_id: ctx.site_a.id,
                   permissions: permissions
                 },
                 actor: ctx.system,
                 context: @boundary
               )
               |> Ash.create(),
             "expected #{inspect(permissions)} to be rejected"
    end
  end

  test "an RBAC manager reads user group names for the grant picker, not user groups at large",
       ctx do
    group = user_group!(ctx.system, ctx.marker)
    manager = user!(ctx.system, ctx.marker, ["settings.rbac.manage"])

    assert {:ok, picked} =
             UserGroup
             |> Ash.Query.for_read(:device_group_grant_picker, %{}, actor: manager)
             |> Ash.read(actor: manager)

    assert %{name: name, metadata: %Ash.NotLoaded{}} = Enum.find(picked, &(&1.id == group.id))
    assert name == group.name

    assert {:ok, []} =
             UserGroup
             |> Ash.Query.for_read(:read, %{}, actor: manager)
             |> Ash.read(actor: manager)
  end

  test "an RBAC manager without devices.view sees true group sizes but no membership records",
       ctx do
    manager = user!(ctx.system, ctx.marker, ["settings.rbac.manage"])

    assert {:ok, groups} =
             DeviceGroup
             |> Ash.Query.for_read(:tree, %{}, actor: manager)
             |> Ash.read(actor: manager)

    ids = Enum.map(groups, & &1.id)
    assert ctx.site_a.id in ids

    counts = Tree.member_counts(ids)
    assert counts[ctx.site_a.id] == 2
    assert counts[ctx.site_b.id] == 2

    assert {:ok, []} =
             DeviceGroupMembership
             |> Ash.Query.for_read(:read, %{}, actor: manager)
             |> Ash.read(actor: manager)
  end

  test "built-in profiles holding devices.update also hold devices.groups.assign", ctx do
    assert :ok = RoleProfileSeeder.seed()

    profiles =
      RoleProfile
      |> Ash.Query.filter(system == true)
      |> Ash.read!(actor: ctx.system)
      |> Enum.filter(&("devices.update" in (&1.permissions || [])))

    assert profiles != []

    for profile <- profiles do
      assert "devices.groups.assign" in profile.permissions, profile.name
    end
  end

  defp rename(device, actor),
    do: update(device, :update, %{name: "renamed-#{System.unique_integer([:positive])}"}, actor)

  defp update(device, action, attrs, actor) do
    device
    |> Ash.Changeset.for_update(action, attrs, actor: actor)
    |> Ash.update()
  end

  defp soft_delete!(device, system) do
    {:ok, deleted} = update(device, :soft_delete, %{deleted_reason: "test"}, system)
    deleted
  end

  defp name_of(device, system) do
    {:ok, found} = Device.get_by_uid(device.uid, true, actor: system)
    found.name
  end

  defp member_uids(group, system) do
    DeviceGroupMembership
    |> Ash.Query.filter(device_group_id == ^group.id)
    |> Ash.read!(actor: system)
    |> Enum.map(& &1.device_uid)
    |> Enum.sort()
  end

  defp assign(actor, uids, add, remove) do
    Device
    |> Ash.ActionInput.for_action(
      :assign_to_group,
      %{device_uids: uids, add_group_ids: add, remove_group_ids: remove},
      actor: actor
    )
    |> Ash.run_action()
  end

  defp assign!(system, uids, add), do: {:ok, _} = assign(system, uids, add, [])

  defp destroy_group(group, system) do
    group
    |> Ash.Changeset.for_destroy(:destroy, %{}, actor: system)
    |> Ash.destroy()
  end

  defp device!(system) do
    n = System.unique_integer([:positive])
    uid = "sr:" <> Ecto.UUID.generate()

    {:ok, device} =
      Device
      |> Ash.Changeset.for_create(
        :create,
        %{
          uid: uid,
          hostname: "dgg-#{n}.example.com",
          name: "dgg-#{n}"
        },
        actor: system
      )
      |> Ash.create()

    device
  end

  defp group!(system, marker, parent_id) do
    {:ok, group} =
      DeviceGroup
      |> Ash.Changeset.for_create(
        :create,
        %{name: "#{marker}-site-#{System.unique_integer([:positive])}", parent_id: parent_id},
        actor: system
      )
      |> Ash.create()

    group
  end

  defp user!(system, marker, permissions) do
    suffix = System.unique_integer([:positive])
    password = "SyntheticScope#{suffix}!"

    {:ok, user} =
      Users.register_with_password(
        %{
          email: "#{marker}-#{suffix}@example.test",
          password: password,
          password_confirmation: password
        },
        actor: system
      )

    profile =
      RoleProfile
      |> Ash.Changeset.for_create(
        :create,
        %{name: "#{marker}-profile-#{suffix}", permissions: permissions},
        actor: system,
        context: @boundary
      )
      |> Ash.create!()

    {:ok, user} = User.update_role_profile(user, %{role_profile_id: profile.id}, actor: system)
    user
  end

  defp user_group!(system, marker) do
    {:ok, group} =
      UserGroup.create_group(
        %{name: "#{marker}-group-#{System.unique_integer([:positive])}"},
        actor: system
      )

    group
  end

  defp grant!(system, marker, user, device_group, permissions) do
    group = user_group!(system, marker)

    {:ok, _membership} =
      UserGroupMembership
      |> Ash.Changeset.for_create(:create_manual, %{user_id: user.id, group_id: group.id},
        actor: system,
        context: @boundary
      )
      |> Ash.create(actor: system)

    {:ok, grant} =
      DeviceGroupGrant
      |> Ash.Changeset.for_create(
        :create,
        %{user_group_id: group.id, device_group_id: device_group.id, permissions: permissions},
        actor: system,
        context: @boundary
      )
      |> Ash.create()

    # The grant boundary's post-commit effect, done by hand here.
    RBAC.invalidate_user_cache(user.id)
    grant
  end
end
