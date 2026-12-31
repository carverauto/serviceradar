defmodule ServiceRadar.Inventory.HardwareEntity do
  @moduledoc """
  Current-state chassis, linecard, module, fan, PSU, and FRU inventory derived
  from `ENTITY-MIB` (`entPhysicalTable`) or `openconfig-platform`.
  """

  use Ash.Resource,
    domain: ServiceRadar.Inventory,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @devices_view_check {ActorHasPermission, permission: "devices.view"}

  @writable_fields [
    :device_uid,
    :entity_index,
    :parent_index,
    :name,
    :description,
    :entity_class,
    :vendor,
    :model_name,
    :serial_number,
    :hardware_rev,
    :firmware_rev,
    :software_rev,
    :is_fru,
    :status,
    :metadata,
    :last_observed_at
  ]

  postgres do
    table "device_hardware_entities"
    repo ServiceRadar.Repo
    schema "platform"
    identity_index_names unique_device_entity: "device_hardware_entities_device_entity_uidx"
  end

  code_interface do
    define :list_by_device, action: :by_device, args: [:device_uid]
  end

  actions do
    defaults [:read, :destroy]

    read :by_device do
      argument :device_uid, :string, allow_nil?: false
      filter expr(device_uid == ^arg(:device_uid))
      prepare build(sort: [entity_class: :asc, name: :asc])
    end

    create :upsert do
      primary? true
      accept @writable_fields
      upsert? true
      upsert_identity :unique_device_entity
      upsert_fields (@writable_fields -- [:device_uid, :entity_index]) ++ [:updated_at]
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()
    read_with_permission(@devices_view_check)
    operator_action_type(:create)
    admin_action_type(:destroy)
  end

  attributes do
    uuid_primary_key :id

    attribute :device_uid, :string, allow_nil?: false, public?: true
    attribute :entity_index, :string, allow_nil?: false, public?: true
    attribute :parent_index, :string, public?: true
    attribute :name, :string, allow_nil?: false, public?: true
    attribute :description, :string, public?: true
    attribute :entity_class, :string, allow_nil?: false, default: "other", public?: true
    attribute :vendor, :string, public?: true
    attribute :model_name, :string, public?: true
    attribute :serial_number, :string, public?: true
    attribute :hardware_rev, :string, public?: true
    attribute :firmware_rev, :string, public?: true
    attribute :software_rev, :string, public?: true
    attribute :is_fru, :boolean, allow_nil?: false, default: false, public?: true
    attribute :status, :string, allow_nil?: false, default: "ok", public?: true
    attribute :metadata, :map, allow_nil?: false, default: %{}, public?: true
    attribute :last_observed_at, :utc_datetime_usec, public?: true

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  identities do
    identity :unique_device_entity, [:device_uid, :entity_index]
  end
end
