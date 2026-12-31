defmodule ServiceRadar.Inventory.HardwareResource do
  @moduledoc """
  Current-state forwarding, TCAM, LOU, RACL, and QoS hardware resource
  utilization snapshot for a device.
  """

  use Ash.Resource,
    domain: ServiceRadar.Inventory,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @devices_view_check {ActorHasPermission, permission: "devices.view"}

  @writable_fields [
    :device_uid,
    :resource_key,
    :name,
    :category,
    :used,
    :limit_value,
    :utilization_pct,
    :unit,
    :status,
    :metadata,
    :source,
    :last_observed_at
  ]

  postgres do
    table "device_hardware_resources"
    repo ServiceRadar.Repo
    schema "platform"
    identity_index_names unique_device_key: "device_hardware_resources_device_key_uidx"

    check_constraints do
      check_constraint :status, "device_hardware_resources_status_check",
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
      prepare build(sort: [category: :asc, name: :asc])
    end

    create :upsert do
      primary? true
      accept @writable_fields
      upsert? true
      upsert_identity :unique_device_key
      upsert_fields (@writable_fields -- [:device_uid, :resource_key]) ++ [:updated_at]
      change &compute_utilization/2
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
    attribute :resource_key, :string, allow_nil?: false, public?: true
    attribute :name, :string, allow_nil?: false, public?: true
    attribute :category, :string, allow_nil?: false, default: "tcam", public?: true
    attribute :used, :float, public?: true
    attribute :limit_value, :float, public?: true
    attribute :utilization_pct, :float, public?: true
    attribute :unit, :string, public?: true
    attribute :status, :string, allow_nil?: false, default: "ok", public?: true
    attribute :metadata, :map, allow_nil?: false, default: %{}, public?: true
    attribute :source, :string, allow_nil?: false, default: "snmp", public?: true
    attribute :last_observed_at, :utc_datetime_usec, public?: true

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  identities do
    identity :unique_device_key, [:device_uid, :resource_key]
  end

  defp compute_utilization(changeset, _context) do
    used = Ash.Changeset.get_attribute(changeset, :used)
    limit = Ash.Changeset.get_attribute(changeset, :limit_value)
    pct = Ash.Changeset.get_attribute(changeset, :utilization_pct)

    computed_pct =
      cond do
        is_number(pct) -> Float.round(pct * 1.0, 2)
        is_number(used) and is_number(limit) and limit > 0 -> Float.round(used / limit * 100.0, 2)
        true -> nil
      end

    status =
      cond do
        is_nil(computed_pct) -> "unknown"
        computed_pct >= 90.0 -> "alert"
        computed_pct >= 75.0 -> "warning"
        true -> "ok"
      end

    changeset
    |> Ash.Changeset.force_change_attribute(:utilization_pct, computed_pct)
    |> Ash.Changeset.force_change_attribute(:status, status)
  end
end
