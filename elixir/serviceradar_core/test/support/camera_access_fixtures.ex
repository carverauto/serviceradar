defmodule ServiceRadar.Test.CameraAccessFixtures do
  @moduledoc false
  # Invented cameras, device groups and users for camera access tests in core and
  # web-ng. Every row is written inside the caller's sandbox.

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Camera.Source
  alias ServiceRadar.Camera.StreamProfile
  alias ServiceRadar.Identity.DeviceGroupGrant
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Identity.RBAC.AuthorizationContext
  alias ServiceRadar.Identity.RBAC.Cache
  alias ServiceRadar.Identity.RoleProfile
  alias ServiceRadar.Identity.User
  alias ServiceRadar.Identity.UserGroup
  alias ServiceRadar.Identity.UserGroupMembership
  alias ServiceRadar.Identity.Users
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceGroup

  @boundary %{privilege_boundary_owned: true}

  def system, do: SystemActor.system(:camera_access_test)

  def group!(parent \\ nil) do
    DeviceGroup
    |> Ash.Changeset.for_create(
      :create,
      %{name: "camera-access-#{unique()}", parent_id: parent && parent.id},
      actor: system()
    )
    |> Ash.create!()
  end

  # A camera on its own device, in `groups`, stored as inventory stores one.
  def camera!(groups, attrs \\ %{}, device_attrs \\ %{}) do
    n = unique()

    device =
      Device
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(
          %{uid: "sr:" <> Ecto.UUID.generate(), hostname: "camera-#{n}.example.com"},
          device_attrs
        ),
        actor: system()
      )
      |> Ash.create!()

    if groups != [], do: assign!(device.uid, groups, [])

    source =
      %{
        device_uid: device.uid,
        vendor: "synthetic",
        vendor_camera_id: "camera-access-#{n}",
        display_name: "Camera #{n}",
        availability_status: "available",
        assigned_agent_id: "agent-example",
        assigned_gateway_id: "gateway-example"
      }
      |> Map.merge(attrs)
      |> Source.upsert_source!(actor: system())

    profile =
      StreamProfile.create_profile!(%{camera_source_id: source.id, profile_name: "main"},
        actor: system()
      )

    %{source: source, profile: profile, id: source.id, device_uid: device.uid}
  end

  def assign!(device_uid, add, remove) do
    {:ok, _} =
      Device
      |> Ash.ActionInput.for_action(
        :assign_to_group,
        %{
          device_uids: [device_uid],
          add_group_ids: Enum.map(add, & &1.id),
          remove_group_ids: Enum.map(remove, & &1.id)
        },
        actor: system()
      )
      |> Ash.run_action()
  end

  # A user whose role profile holds exactly `permissions`.
  def user!(permissions) do
    n = unique()
    password = "SyntheticCamera#{n}!"

    {:ok, user} =
      Users.register_with_password(
        %{
          email: "camera-access-#{n}@example.test",
          password: password,
          password_confirmation: password
        },
        actor: system()
      )

    profile =
      RoleProfile
      |> Ash.Changeset.for_create(
        :create,
        %{name: "camera-access-#{n}", permissions: permissions},
        actor: system(),
        context: @boundary
      )
      |> Ash.create!()

    {:ok, user} = User.update_role_profile(user, %{role_profile_id: profile.id}, actor: system())
    user
  end

  # The grant boundary owns its transaction, so inside a sandbox the grant is
  # written directly and the member's cached context dropped by hand.
  def grant!(user, group, permissions) do
    {:ok, user_group} =
      UserGroup.create_group(%{name: "camera-access-#{unique()}"}, actor: system())

    UserGroupMembership
    |> Ash.Changeset.for_create(:create_manual, %{user_id: user.id, group_id: user_group.id},
      actor: system(),
      context: @boundary
    )
    |> Ash.create!(actor: system())

    grant =
      DeviceGroupGrant
      |> Ash.Changeset.for_create(
        :create,
        %{user_group_id: user_group.id, device_group_id: group.id, permissions: permissions},
        actor: system(),
        context: @boundary
      )
      |> Ash.create!()

    RBAC.invalidate_user_cache(user.id)
    grant
  end

  def revoke!(user, grant) do
    grant
    |> Ash.Changeset.for_destroy(:destroy, %{}, actor: system(), context: @boundary)
    |> Ash.destroy!()

    RBAC.invalidate_user_cache(user.id)
  end

  # A synthetic actor stands for a user with no stored row. Camera access checks
  # a user's current authorization context as well as what the actor carries, so
  # its carried permissions become that cached context for the test.
  def cache_actor!(%{id: id, permissions: permissions} = actor) do
    if !Process.whereis(Cache), do: ExUnit.Callbacks.start_supervised!(Cache)
    Cache.put(id, %AuthorizationContext{permissions: MapSet.new(permissions)})
    ExUnit.Callbacks.on_exit(fn -> Cache.invalidate(id) end)
    actor
  end

  defp unique, do: System.unique_integer([:positive])
end
