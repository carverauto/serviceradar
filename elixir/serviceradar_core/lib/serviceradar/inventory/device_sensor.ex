defmodule ServiceRadar.Inventory.DeviceSensor do
  @moduledoc """
  Current-state hardware environmental sensor inventory (temperature, fan, PSU,
  voltage, current, power, humidity) with thresholds and health state.

  Time-series sensor readings flow strictly through NATS JetStream ->
  `telemetry-writer` -> StarRocks/CNPG.
  """

  use Ash.Resource,
    domain: ServiceRadar.Inventory,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @devices_view_check {ActorHasPermission, permission: "devices.view"}

  @writable_fields [
    :device_uid,
    :sensor_index,
    :entity_index,
    :name,
    :sensor_class,
    :value,
    :unit,
    :status,
    :low_warn,
    :low_alarm,
    :high_warn,
    :high_alarm,
    :source,
    :last_observed_at
  ]

  postgres do
    table "device_sensors"
    repo ServiceRadar.Repo
    schema "platform"
    identity_index_names unique_device_sensor: "device_sensors_device_sensor_uidx"

    check_constraints do
      check_constraint :status, "device_sensors_status_check",
        check: "status IN ('ok', 'warning', 'alert', 'unknown')",
        message: "must be ok, warning, alert, or unknown"
    end
  end

  code_interface do
    define :list_by_device, action: :by_device, args: [:device_uid]
  end

  actions do
    defaults [:read, :destroy]

    read :by_device do
      argument :device_uid, :string, allow_nil?: false
      filter expr(device_uid == ^arg(:device_uid))
      prepare build(sort: [sensor_class: :asc, name: :asc])
    end

    create :upsert do
      primary? true
      accept @writable_fields
      upsert? true
      upsert_identity :unique_device_sensor
      upsert_fields (@writable_fields -- [:device_uid, :sensor_index]) ++ [:updated_at]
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
    attribute :sensor_index, :string, allow_nil?: false, public?: true
    attribute :entity_index, :string, public?: true
    attribute :name, :string, allow_nil?: false, public?: true
    attribute :sensor_class, :string, allow_nil?: false, default: "other", public?: true
    attribute :value, :float, public?: true
    attribute :unit, :string, public?: true
    attribute :status, :string, allow_nil?: false, default: "unknown", public?: true
    attribute :low_warn, :float, public?: true
    attribute :low_alarm, :float, public?: true
    attribute :high_warn, :float, public?: true
    attribute :high_alarm, :float, public?: true
    attribute :source, :string, allow_nil?: false, default: "snmp", public?: true
    attribute :last_observed_at, :utc_datetime_usec, public?: true

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  identities do
    identity :unique_device_sensor, [:device_uid, :sensor_index]
  end
end
