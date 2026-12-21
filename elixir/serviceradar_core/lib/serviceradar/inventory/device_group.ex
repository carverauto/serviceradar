defmodule ServiceRadar.Inventory.DeviceGroup do
  @moduledoc """
  Device group resource for organizing devices.

  Groups provide a way to organize devices into logical categories
  for management, reporting, and policy application.

  ## OCSF Alignment

  Aligns with OCSF Group object attributes:
  - `name` - Group name
  - `desc` - Group description
  - `type` - Group type classification
  - `uid` - Unique identifier

  ## Group Types

  - `location` - Geographic or physical location grouping
  - `department` - Organizational department
  - `environment` - Environment classification (prod, staging, dev)
  - `function` - Functional role (web servers, databases, etc.)
  - `custom` - User-defined grouping

  ## Membership and access

  Devices join groups through `ServiceRadar.Inventory.DeviceGroupMembership`;
  a device can belong to any number of groups. A
  `ServiceRadar.Identity.DeviceGroupGrant` on a group covers the group and
  every descendant, so creating, moving or deleting a group changes what
  cached grants cover and flushes the RBAC cache.

  Managing the tree needs `settings.rbac.manage`, because the tree is part of
  what grants mean; reading it needs `devices.view` or `settings.rbac.manage`. A group cannot be moved under itself or a descendant, and
  cannot be deleted while it still has member devices or child groups.
  """

  use Ash.Resource,
    domain: ServiceRadar.Inventory,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  alias ServiceRadar.Identity.Changes.InvalidateRbacCache
  alias ServiceRadar.Inventory.Changes.SerializeDeviceGroupMove
  alias ServiceRadar.Inventory.DeviceGroupMembership
  alias ServiceRadar.Inventory.Validations.DeviceGroupDeletable
  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @devices_view_check {ActorHasPermission, permission: "devices.view"}
  @rbac_manage_check {ActorHasPermission, permission: "settings.rbac.manage"}
  @group_fields [:name, :desc, :type, :parent_id, :metadata]

  postgres do
    table "device_groups"
    repo ServiceRadar.Repo
    schema "platform"
  end

  json_api do
    type "device-group"

    routes do
      base "/device-groups"

      get :by_id
      index :read
      post :create
      patch :update
      delete :destroy
    end
  end

  code_interface do
    define :get_by_id, action: :by_id, args: [:id]
    define :list_by_type, action: :by_type, args: [:type]
    define :list_root_groups, action: :root_groups
  end

  actions do
    defaults [:read]

    read :by_id do
      argument :id, :uuid, allow_nil?: false
      get? true
      filter expr(id == ^arg(:id))
    end

    read :by_type do
      argument :type, :atom, allow_nil?: false
      filter expr(type == ^arg(:type))
    end

    read :root_groups do
      description "Groups with no parent"
      filter expr(is_nil(parent_id))
    end

    read :tree do
      description "Every group, for rendering and choosing from the tree"
      prepare build(sort: [name: :asc])
    end

    create :create do
      accept @group_fields
      change InvalidateRbacCache
    end

    update :update do
      description "Rename, retype or move a group (parent_id)"
      require_atomic? false
      accept @group_fields
      change SerializeDeviceGroupMove
      change InvalidateRbacCache
    end

    destroy :destroy do
      primary? true
      validate DeviceGroupDeletable
      change InvalidateRbacCache
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()

    policy action_type(:read) do
      authorize_if @devices_view_check
      authorize_if @rbac_manage_check
    end

    action_type_with_permission([:create, :update, :destroy], @rbac_manage_check)
  end

  attributes do
    uuid_primary_key :id

    attribute :name, :string do
      allow_nil? false
      public? true
      constraints min_length: 1, max_length: 255
      description "Group display name"
    end

    attribute :desc, :string do
      public? true
      description "Group description"
    end

    attribute :type, :atom do
      default :custom
      public? true
      constraints one_of: [:location, :department, :environment, :function, :custom]
      description "Group type classification"
    end

    attribute :parent_id, :uuid do
      public? true
      description "Parent group ID for hierarchical grouping"
    end

    attribute :metadata, :map do
      default %{}
      public? true
      description "Additional metadata"
    end

    create_timestamp :created_at
    update_timestamp :updated_at
  end

  relationships do
    has_many :memberships, DeviceGroupMembership do
      destination_attribute :device_group_id
      description "Memberships of devices in this group"
    end

    many_to_many :devices, ServiceRadar.Inventory.Device do
      through DeviceGroupMembership
      source_attribute_on_join_resource :device_group_id
      destination_attribute :uid
      destination_attribute_on_join_resource :device_uid
      public? true
      description "Devices in this group"
    end

    belongs_to :parent, __MODULE__ do
      source_attribute :parent_id
      destination_attribute :id
      allow_nil? true
      public? true
      description "Parent group for hierarchical organization"
    end

    has_many :children, __MODULE__ do
      source_attribute :id
      destination_attribute :parent_id
      public? true
      description "Child groups"
    end
  end

  calculations do
    calculate :display_name,
              :string,
              expr(
                if not is_nil(desc) and desc != "" do
                  name <> " - " <> desc
                else
                  name
                end
              )

    calculate :type_label,
              :string,
              expr(
                cond do
                  type == :location -> "Location"
                  type == :department -> "Department"
                  type == :environment -> "Environment"
                  type == :function -> "Function"
                  type == :custom -> "Custom"
                  true -> "Unknown"
                end
              )

    calculate :has_children, :boolean, expr(exists(children, true))

    calculate :is_empty, :boolean, expr(member_count == 0)
  end

  aggregates do
    count :member_count, :memberships do
      description "Number of devices that are members of this group"
      # credo:disable-for-next-line ServiceRadar.Credo.Check.Warning.AuthorizeFalseUsage
      authorize? false
    end
  end

  identities do
    identity :unique_name, [:name]
  end
end
