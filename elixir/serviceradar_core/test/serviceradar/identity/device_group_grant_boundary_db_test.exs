defmodule ServiceRadar.Identity.DeviceGroupGrantBoundaryDbTest do
  @moduledoc """
  The device group grant boundary: granting, narrowing and revoking a grant, and
  removing a member from the granted user group, each change what the member's
  cached authorization context reports on the very next check, with no TTL wait.

  Unboxed because the boundary owns its transaction and runs its effects after
  commit. Policy behavior for a given context is covered by
  `ServiceRadar.Inventory.DeviceGroupGrantPolicyDbTest`.
  """
  use ServiceRadar.DataCase, async: false

  import Ecto.Query

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.DeviceGroupGrantPolicy
  alias ServiceRadar.Identity.PrivilegedMembership
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Identity.RBAC.AuthorizationContext
  alias ServiceRadar.Identity.RBAC.Cache
  alias ServiceRadar.Identity.RoleProfile
  alias ServiceRadar.Identity.User
  alias ServiceRadar.Identity.UserGroup
  alias ServiceRadar.Identity.Users
  alias ServiceRadar.Inventory.DeviceGroup
  alias ServiceRadar.Repo
  alias ServiceRadar.TestSupport

  @moduletag :integration
  @moduletag sandbox: :unboxed

  @boundary %{privilege_boundary_owned: true}

  setup_all do
    TestSupport.start_core!()
    :ok
  end

  setup do
    marker = "dgg-boundary-#{System.unique_integer([:positive])}"
    system = SystemActor.system(:device_group_grant_boundary_db_test)
    on_exit(fn -> cleanup!(marker) end)

    admin =
      user!(system, marker, "admin", ["settings.rbac.manage", "identity.user_groups.manage"])

    member = user!(system, marker, "member", ["devices.view"])
    user_group = user_group!(system, marker)
    parent = device_group!(system, marker, nil)
    child = device_group!(system, marker, parent.id)

    {:ok, membership} =
      PrivilegedMembership.add(%{user: admin}, user_group.id, member.id, %{}, audit_opts(self()))

    flush_audits()

    %{
      marker: marker,
      scope: %{user: admin},
      member: member,
      membership: membership,
      user_group: user_group,
      parent: parent,
      child: child
    }
  end

  test "create, narrow and delete apply on the member's next check", ctx do
    # Prime the cache with the pre-grant context.
    assert ids(ctx.member, "devices.update") == []

    assert {:ok, grant} =
             DeviceGroupGrantPolicy.create(
               ctx.scope,
               %{
                 user_group_id: ctx.user_group.id,
                 device_group_id: ctx.parent.id,
                 permissions: ["devices.update", "devices.cameras.view"]
               },
               audit_opts(self())
             )

    assert_receive {:audit, create_audit}
    assert create_audit[:resource_type] == "device_group_grant"
    assert ids(ctx.member, "devices.update") == Enum.sort([ctx.parent.id, ctx.child.id])

    assert {:ok, _} =
             DeviceGroupGrantPolicy.update(
               ctx.scope,
               grant.id,
               %{permissions: ["devices.cameras.view"]},
               audit_opts(self())
             )

    assert ids(ctx.member, "devices.update") == []
    assert ids(ctx.member, "devices.cameras.view") == Enum.sort([ctx.parent.id, ctx.child.id])

    assert {:ok, _} = DeviceGroupGrantPolicy.delete(ctx.scope, grant.id, audit_opts(self()))
    assert ids(ctx.member, "devices.cameras.view") == []
  end

  test "removing the member from the granted user group applies on the next check", ctx do
    assert {:ok, _grant} =
             DeviceGroupGrantPolicy.create(
               ctx.scope,
               %{
                 user_group_id: ctx.user_group.id,
                 device_group_id: ctx.child.id,
                 permissions: ["devices.update"]
               },
               audit_opts(self())
             )

    assert ids(ctx.member, "devices.update") == [ctx.child.id]

    assert {:ok, _} =
             PrivilegedMembership.remove(ctx.scope, ctx.membership.id, audit_opts(self()))

    assert ids(ctx.member, "devices.update") == []
  end

  test "a grant change clears contexts of users no membership snapshot would name", ctx do
    assert {:ok, grant} =
             DeviceGroupGrantPolicy.create(
               ctx.scope,
               %{
                 user_group_id: ctx.user_group.id,
                 device_group_id: ctx.child.id,
                 permissions: ["devices.update"]
               },
               audit_opts(self())
             )

    system = SystemActor.system(:device_group_grant_boundary_db_test)
    outsider = user!(system, ctx.marker, "outsider", ["devices.view"])

    stale = %AuthorizationContext{
      permissions: MapSet.new(["devices.view"]),
      device_group_ids: %{"devices.update" => [ctx.child.id]}
    }

    :ok = Cache.put(outsider.id, stale)
    assert ids(outsider, "devices.update") == [ctx.child.id]

    assert {:ok, _} = DeviceGroupGrantPolicy.delete(ctx.scope, grant.id, audit_opts(self()))

    assert ids(outsider, "devices.update") == []
  end

  test "a caller without settings.rbac.manage cannot grant", ctx do
    assert {:error, _reason} =
             DeviceGroupGrantPolicy.create(
               %{user: ctx.member},
               %{
                 user_group_id: ctx.user_group.id,
                 device_group_id: ctx.parent.id,
                 permissions: ["devices.update"]
               },
               audit_opts(self())
             )

    assert ids(ctx.member, "devices.update") == []
  end

  defp flush_audits do
    receive do
      {:audit, _} -> flush_audits()
    after
      0 -> :ok
    end
  end

  # Each call is a fresh request: the member's context comes from the shared cache
  # or, after an invalidation, from the database.
  defp ids(user, key), do: RBAC.granted_device_group_ids(user, key)

  # Audit writes are observed, not persisted; cache invalidation stays real.
  defp audit_opts(test_pid) do
    [
      audit_writer: fn audit ->
        send(test_pid, {:audit, audit})
        :ok
      end
    ]
  end

  defp user!(system, marker, label, permissions) do
    suffix = System.unique_integer([:positive])
    password = "SyntheticGrant#{suffix}!"

    {:ok, user} =
      Users.register_with_password(
        %{
          email: "#{label}-#{marker}-#{suffix}@example.test",
          password: password,
          password_confirmation: password
        },
        actor: system
      )

    profile =
      RoleProfile
      |> Ash.Changeset.for_create(
        :create,
        %{name: "#{marker}-#{label}-#{suffix}", permissions: permissions},
        actor: system,
        context: @boundary
      )
      |> Ash.create!()

    {:ok, user} = User.update_role_profile(user, %{role_profile_id: profile.id}, actor: system)
    user
  end

  defp user_group!(system, marker) do
    {:ok, group} =
      UserGroup.create_group(%{name: "#{marker}-group-#{System.unique_integer([:positive])}"},
        actor: system
      )

    group
  end

  defp device_group!(system, marker, parent_id) do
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

  # Grants and memberships cascade from their user group; children are deleted
  # before parents because device_groups.parent_id does not cascade.
  defp cleanup!(marker) do
    groups =
      from(g in "user_groups", prefix: "platform", where: like(g.name, ^"#{marker}-group-%"))

    users =
      from(u in "ng_users",
        prefix: "platform",
        where: like(u.email, ^"%-#{marker}-%@example.test")
      )

    profiles = from(p in "role_profiles", prefix: "platform", where: like(p.name, ^"#{marker}-%"))

    sites =
      from(d in "device_groups", prefix: "platform", where: like(d.name, ^"#{marker}-site-%"))

    Repo.delete_all(groups)
    Repo.delete_all(users)
    Repo.delete_all(profiles)
    Repo.delete_all(from(d in sites, where: not is_nil(d.parent_id)))
    Repo.delete_all(sites)

    for query <- [groups, users, profiles, sites], do: refute(Repo.exists?(query))
    RBAC.invalidate_all_caches()
  end
end
