defmodule ServiceRadar.Inventory.DeviceGroupMembership do
  @moduledoc """
  One device's membership in one device group.

  A device can belong to any number of groups, so groups can model location,
  function and team at once. Membership is also what scoped authorization reads
  (see `ServiceRadar.Policies.Checks.GrantedDeviceGroup`): a device group grant
  covers the devices that are members of the granted group or a descendant.

  Rows are written only by `Device :assign_to_group`, which is authorized by the
  fleet-wide `devices.groups.assign` permission. That is deliberate: a grant
  must never be able to widen itself, so the action that changes membership is
  one no grant can confer.
  """

  use Ash.Resource,
    domain: ServiceRadar.Inventory,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @devices_view_check {ActorHasPermission, permission: "devices.view"}

  postgres do
    table "device_group_memberships"
    repo ServiceRadar.Repo
    schema "platform"
    migrate? false

    references do
      reference :device, on_delete: :delete
      reference :device_group, on_delete: :delete
    end
  end

  actions do
    defaults [:read]
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()
    read_with_permission(@devices_view_check)
  end

  attributes do
    uuid_primary_key :id

    attribute :device_uid, :string do
      allow_nil? false
      public? true
    end

    attribute :device_group_id, :uuid do
      allow_nil? false
      public? true
    end

    create_timestamp :inserted_at
  end

  relationships do
    belongs_to :device, ServiceRadar.Inventory.Device do
      source_attribute :device_uid
      destination_attribute :uid
      attribute_type :string
      define_attribute? false
      allow_nil? false
      public? true
    end

    belongs_to :device_group, ServiceRadar.Inventory.DeviceGroup do
      source_attribute :device_group_id
      define_attribute? false
      allow_nil? false
      public? true
    end
  end

  identities do
    identity :unique_device_group, [:device_uid, :device_group_id]
  end
end
