defmodule ServiceRadar.Identity.DeviceGroupGrant do
  @moduledoc """
  Grants a user group scoped permissions on a device group and every descendant
  group.

  Members of `user_group` may use each listed permission on the devices that
  are members of `device_group` or of a group below it. Only scopable keys are
  allowed (`devices.update`, `devices.cameras.view`,
  `devices.cameras.recordings.view`), so a grant can never confer delete,
  restore, group assignment or any other device action.

  Grants only widen access: an actor holding the fleet-wide key is unaffected.
  Writes go through `ServiceRadar.Identity.DeviceGroupGrantPolicy`, which needs
  `settings.rbac.manage`, invalidates the cached authorization context of every
  member of the user group after commit, and records an audit event.
  """

  use Ash.Resource,
    domain: ServiceRadar.Identity,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Identity.Changes.InvalidateRbacCache
  alias ServiceRadar.Identity.Changes.RequirePrivilegeBoundary
  alias ServiceRadar.Identity.Validations.ScopablePermissionKeys
  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @rbac_manage_check {ActorHasPermission, permission: "settings.rbac.manage"}

  postgres do
    table "device_group_grants"
    repo ServiceRadar.Repo
    schema "platform"
    migrate? false

    references do
      reference :user_group, on_delete: :delete
      reference :device_group, on_delete: :delete
    end

    check_constraints do
      check_constraint :permissions, "device_group_grants_scopable_permissions",
        message: "must list only scopable permission keys"
    end
  end

  code_interface do
    define :list, action: :read
  end

  actions do
    defaults [:read]

    read :by_id do
      argument :id, :uuid, allow_nil?: false
      get? true
      filter expr(id == ^arg(:id))
    end

    read :for_user_group do
      argument :user_group_id, :uuid, allow_nil?: false
      filter expr(user_group_id == ^arg(:user_group_id))
    end

    create :create do
      accept [:user_group_id, :device_group_id, :permissions, :metadata]
      validate ScopablePermissionKeys
      validate RequirePrivilegeBoundary
      change InvalidateRbacCache
    end

    update :update do
      accept [:permissions, :metadata]
      validate ScopablePermissionKeys
      validate RequirePrivilegeBoundary
      change InvalidateRbacCache
    end

    destroy :destroy do
      primary? true
      validate RequirePrivilegeBoundary
      change InvalidateRbacCache
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()
    action_type_with_permission([:read, :create, :update, :destroy], @rbac_manage_check)
  end

  attributes do
    uuid_primary_key :id

    attribute :user_group_id, :uuid do
      allow_nil? false
      public? true
    end

    attribute :device_group_id, :uuid do
      allow_nil? false
      public? true
    end

    attribute :permissions, {:array, :string} do
      allow_nil? false
      public? true
      default []
      description "Scopable permission keys this grant confers on the device group subtree"
    end

    attribute :metadata, :map do
      allow_nil? false
      public? true
      default %{}
    end

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  relationships do
    belongs_to :user_group, ServiceRadar.Identity.UserGroup do
      allow_nil? false
      define_attribute? false
      source_attribute :user_group_id
      public? true
    end

    belongs_to :device_group, ServiceRadar.Inventory.DeviceGroup do
      allow_nil? false
      define_attribute? false
      source_attribute :device_group_id
      public? true
    end
  end

  identities do
    identity :unique_pair, [:user_group_id, :device_group_id]
  end
end
