defmodule ServiceRadar.Inventory.Transceiver do
  @moduledoc """
  Current-state optical transceiver inventory, SFF-8472 / OpenConfig thresholds,
  computed directional dB margins, and per-lane DOM readings for a device interface.

  Time-series optical readings (RX/TX dBm, bias mA, temperature C, voltage V)
  flow strictly through NATS JetStream -> `telemetry-writer` -> StarRocks/CNPG.
  """

  use Ash.Resource,
    domain: ServiceRadar.Inventory,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Inventory.OpticalHealth
  alias ServiceRadar.Policies.Checks.ActorHasPermission

  @devices_view_check {ActorHasPermission, permission: "devices.view"}

  @writable_fields [
    :device_uid,
    :if_index,
    :if_name,
    :component_name,
    :form_factor,
    :vendor,
    :part_number,
    :serial_number,
    :wavelength_nm,
    :rx_power_dbm,
    :tx_power_dbm,
    :bias_ma,
    :temp_c,
    :voltage_v,
    :pre_fec_ber,
    :post_fec_uncorrectable,
    :rx_low_alarm_dbm,
    :rx_low_warn_dbm,
    :rx_high_warn_dbm,
    :rx_high_alarm_dbm,
    :tx_low_alarm_dbm,
    :tx_low_warn_dbm,
    :tx_high_warn_dbm,
    :tx_high_alarm_dbm,
    :temp_high_warn_c,
    :temp_high_alarm_c,
    :lane_readings,
    :source,
    :last_observed_at
  ]

  postgres do
    table "device_transceivers"
    repo ServiceRadar.Repo
    schema "platform"
    identity_index_names unique_device_if: "device_transceivers_device_if_uidx"

    check_constraints do
      check_constraint :health, "device_transceivers_health_check",
        check: "health IN ('ok', 'warning', 'alert', 'no_readings')",
        message: "must be ok, warning, alert, or no_readings"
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
      prepare build(sort: [if_name: :asc])
    end

    read :triage do
      argument :health, :string, allow_nil?: true
      argument :device_uid, :string, allow_nil?: true
      argument :vendor, :string, allow_nil?: true
      argument :form_factor, :string, allow_nil?: true
      prepare build(sort: [rx_margin_db: :asc, tx_margin_db: :asc, if_name: :asc])
    end

    create :upsert do
      primary? true
      accept @writable_fields
      upsert? true
      upsert_identity :unique_device_if

      upsert_fields [
        :if_index,
        :component_name,
        :form_factor,
        :vendor,
        :part_number,
        :serial_number,
        :wavelength_nm,
        :health,
        :rx_power_dbm,
        :tx_power_dbm,
        :bias_ma,
        :temp_c,
        :voltage_v,
        :pre_fec_ber,
        :post_fec_uncorrectable,
        :rx_low_alarm_dbm,
        :rx_low_warn_dbm,
        :rx_high_warn_dbm,
        :rx_high_alarm_dbm,
        :tx_low_alarm_dbm,
        :tx_low_warn_dbm,
        :tx_high_warn_dbm,
        :tx_high_alarm_dbm,
        :temp_high_warn_c,
        :temp_high_alarm_c,
        :rx_margin_db,
        :tx_margin_db,
        :rx_low_margin,
        :rx_high_margin,
        :tx_low_margin,
        :tx_high_margin,
        :margin_flags,
        :lane_readings,
        :source,
        :last_observed_at,
        :updated_at
      ]

      change &apply_optical_evaluation/2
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
    attribute :if_index, :integer, public?: true
    attribute :if_name, :string, allow_nil?: false, public?: true
    attribute :component_name, :string, public?: true
    attribute :form_factor, :string, public?: true
    attribute :vendor, :string, public?: true
    attribute :part_number, :string, public?: true
    attribute :serial_number, :string, public?: true
    attribute :wavelength_nm, :float, public?: true

    attribute :health, :string, allow_nil?: false, default: "no_readings", public?: true
    attribute :rx_power_dbm, :float, public?: true
    attribute :tx_power_dbm, :float, public?: true
    attribute :bias_ma, :float, public?: true
    attribute :temp_c, :float, public?: true
    attribute :voltage_v, :float, public?: true
    attribute :pre_fec_ber, :float, public?: true
    attribute :post_fec_uncorrectable, :integer, public?: true

    attribute :rx_low_alarm_dbm, :float, public?: true
    attribute :rx_low_warn_dbm, :float, public?: true
    attribute :rx_high_warn_dbm, :float, public?: true
    attribute :rx_high_alarm_dbm, :float, public?: true
    attribute :tx_low_alarm_dbm, :float, public?: true
    attribute :tx_low_warn_dbm, :float, public?: true
    attribute :tx_high_warn_dbm, :float, public?: true
    attribute :tx_high_alarm_dbm, :float, public?: true
    attribute :temp_high_warn_c, :float, public?: true
    attribute :temp_high_alarm_c, :float, public?: true

    attribute :rx_margin_db, :float, public?: true
    attribute :tx_margin_db, :float, public?: true
    attribute :rx_low_margin, :boolean, allow_nil?: false, default: false, public?: true
    attribute :rx_high_margin, :boolean, allow_nil?: false, default: false, public?: true
    attribute :tx_low_margin, :boolean, allow_nil?: false, default: false, public?: true
    attribute :tx_high_margin, :boolean, allow_nil?: false, default: false, public?: true
    attribute :margin_flags, {:array, :string}, allow_nil?: false, default: [], public?: true
    attribute :lane_readings, :map, allow_nil?: false, default: %{}, public?: true
    attribute :source, :string, allow_nil?: false, default: "snmp", public?: true
    attribute :last_observed_at, :utc_datetime_usec, public?: true

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  identities do
    identity :unique_device_if, [:device_uid, :if_name]
  end

  defp apply_optical_evaluation(changeset, _context) do
    attrs =
      Map.new(@writable_fields, fn field ->
        {field, Ash.Changeset.get_attribute(changeset, field)}
      end)

    eval = OpticalHealth.evaluate(attrs)

    lane_payload =
      case eval.lane_readings do
        [] -> %{"lanes" => []}
        lanes -> %{"lanes" => lanes}
      end

    changeset
    |> Ash.Changeset.force_change_attribute(:health, eval.health)
    |> Ash.Changeset.force_change_attribute(:rx_margin_db, eval.rx_margin_db)
    |> Ash.Changeset.force_change_attribute(:tx_margin_db, eval.tx_margin_db)
    |> Ash.Changeset.force_change_attribute(:rx_low_margin, eval.rx_low_margin)
    |> Ash.Changeset.force_change_attribute(:rx_high_margin, eval.rx_high_margin)
    |> Ash.Changeset.force_change_attribute(:tx_low_margin, eval.tx_low_margin)
    |> Ash.Changeset.force_change_attribute(:tx_high_margin, eval.tx_high_margin)
    |> Ash.Changeset.force_change_attribute(:margin_flags, eval.margin_flags)
    |> Ash.Changeset.force_change_attribute(:rx_power_dbm, eval.rx_power_dbm)
    |> Ash.Changeset.force_change_attribute(:tx_power_dbm, eval.tx_power_dbm)
    |> Ash.Changeset.force_change_attribute(:bias_ma, eval.bias_ma)
    |> Ash.Changeset.force_change_attribute(:lane_readings, lane_payload)
  end
end
