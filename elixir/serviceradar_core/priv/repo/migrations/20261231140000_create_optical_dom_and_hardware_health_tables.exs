defmodule ServiceRadar.Repo.Migrations.CreateOpticalDomAndHardwareHealthTables do
  @moduledoc """
  Creates current-state inventory tables for optical transceivers, hardware
  environmental sensors, chassis/FRU entities, and forwarding/TCAM resources
  in the `platform` schema. Also adds nullable `uptime_seconds` and
  `last_reboot_at` projection columns on `platform.ocsf_devices`.
  """
  use Ecto.Migration

  @prefix "platform"

  def up do
    create_if_not_exists table(:device_transceivers, primary_key: false, prefix: @prefix) do
      add(:id, :uuid, primary_key: true, null: false, default: fragment("gen_random_uuid()"))
      add(:device_uid, :text, null: false)
      add(:if_index, :integer)
      add(:if_name, :text, null: false)
      add(:component_name, :text)
      add(:form_factor, :text)
      add(:vendor, :text)
      add(:part_number, :text)
      add(:serial_number, :text)
      add(:wavelength_nm, :float)
      add(:health, :text, null: false, default: "no_readings")
      add(:rx_power_dbm, :float)
      add(:tx_power_dbm, :float)
      add(:bias_ma, :float)
      add(:temp_c, :float)
      add(:voltage_v, :float)
      add(:pre_fec_ber, :float)
      add(:post_fec_uncorrectable, :bigint)
      add(:rx_low_alarm_dbm, :float)
      add(:rx_low_warn_dbm, :float)
      add(:rx_high_warn_dbm, :float)
      add(:rx_high_alarm_dbm, :float)
      add(:tx_low_alarm_dbm, :float)
      add(:tx_low_warn_dbm, :float)
      add(:tx_high_warn_dbm, :float)
      add(:tx_high_alarm_dbm, :float)
      add(:temp_high_warn_c, :float)
      add(:temp_high_alarm_c, :float)
      add(:rx_margin_db, :float)
      add(:tx_margin_db, :float)
      add(:rx_low_margin, :boolean, null: false, default: false)
      add(:rx_high_margin, :boolean, null: false, default: false)
      add(:tx_low_margin, :boolean, null: false, default: false)
      add(:tx_high_margin, :boolean, null: false, default: false)
      add(:margin_flags, {:array, :text}, null: false, default: [])
      add(:lane_readings, :map, null: false, default: %{})
      add(:source, :text, null: false, default: "snmp")
      add(:last_observed_at, :utc_datetime_usec)
      add(:inserted_at, :utc_datetime_usec, null: false, default: fragment("now()"))
      add(:updated_at, :utc_datetime_usec, null: false, default: fragment("now()"))
    end

    create_if_not_exists unique_index(:device_transceivers, [:device_uid, :if_name],
                           name: :device_transceivers_device_if_uidx,
                           prefix: @prefix
                         )

    create_if_not_exists index(:device_transceivers, [:health],
                           name: :device_transceivers_health_idx,
                           prefix: @prefix
                         )

    create_if_not_exists index(:device_transceivers, [:device_uid, :health],
                           name: :device_transceivers_device_health_idx,
                           prefix: @prefix
                         )

    create_if_not_exists index(:device_transceivers, [:rx_margin_db],
                           name: :device_transceivers_rx_margin_idx,
                           prefix: @prefix
                         )

    create_if_not_exists index(:device_transceivers, [:tx_margin_db],
                           name: :device_transceivers_tx_margin_idx,
                           prefix: @prefix
                         )

    execute("""
    DO $$
    BEGIN
      IF NOT EXISTS (
        SELECT 1 FROM pg_constraint c
        JOIN pg_class t ON t.oid = c.conrelid
        JOIN pg_namespace n ON n.oid = t.relnamespace
        WHERE n.nspname = '#{@prefix}' AND t.relname = 'device_transceivers'
          AND c.conname = 'device_transceivers_health_check'
      ) THEN
        ALTER TABLE #{@prefix}.device_transceivers
          ADD CONSTRAINT device_transceivers_health_check
          CHECK (health IN ('ok', 'warning', 'alert', 'no_readings'));
      END IF;
    END $$;
    """)

    create_if_not_exists table(:device_sensors, primary_key: false, prefix: @prefix) do
      add(:id, :uuid, primary_key: true, null: false, default: fragment("gen_random_uuid()"))
      add(:device_uid, :text, null: false)
      add(:sensor_index, :text, null: false)
      add(:entity_index, :text)
      add(:name, :text, null: false)
      add(:sensor_class, :text, null: false, default: "other")
      add(:value, :float)
      add(:unit, :text)
      add(:status, :text, null: false, default: "unknown")
      add(:low_warn, :float)
      add(:low_alarm, :float)
      add(:high_warn, :float)
      add(:high_alarm, :float)
      add(:source, :text, null: false, default: "snmp")
      add(:last_observed_at, :utc_datetime_usec)
      add(:inserted_at, :utc_datetime_usec, null: false, default: fragment("now()"))
      add(:updated_at, :utc_datetime_usec, null: false, default: fragment("now()"))
    end

    create_if_not_exists unique_index(:device_sensors, [:device_uid, :sensor_index],
                           name: :device_sensors_device_sensor_uidx,
                           prefix: @prefix
                         )

    create_if_not_exists index(:device_sensors, [:device_uid, :sensor_class],
                           name: :device_sensors_device_class_idx,
                           prefix: @prefix
                         )

    create_if_not_exists index(:device_sensors, [:status],
                           name: :device_sensors_status_idx,
                           prefix: @prefix
                         )

    execute("""
    DO $$
    BEGIN
      IF NOT EXISTS (
        SELECT 1 FROM pg_constraint c
        JOIN pg_class t ON t.oid = c.conrelid
        JOIN pg_namespace n ON n.oid = t.relnamespace
        WHERE n.nspname = '#{@prefix}' AND t.relname = 'device_sensors'
          AND c.conname = 'device_sensors_status_check'
      ) THEN
        ALTER TABLE #{@prefix}.device_sensors
          ADD CONSTRAINT device_sensors_status_check
          CHECK (status IN ('ok', 'warning', 'alert', 'unknown'));
      END IF;
    END $$;
    """)

    create_if_not_exists table(:device_hardware_entities, primary_key: false, prefix: @prefix) do
      add(:id, :uuid, primary_key: true, null: false, default: fragment("gen_random_uuid()"))
      add(:device_uid, :text, null: false)
      add(:entity_index, :text, null: false)
      add(:parent_index, :text)
      add(:name, :text, null: false)
      add(:description, :text)
      add(:entity_class, :text, null: false, default: "other")
      add(:vendor, :text)
      add(:model_name, :text)
      add(:serial_number, :text)
      add(:hardware_rev, :text)
      add(:firmware_rev, :text)
      add(:software_rev, :text)
      add(:is_fru, :boolean, null: false, default: false)
      add(:status, :text, null: false, default: "ok")
      add(:metadata, :map, null: false, default: %{})
      add(:last_observed_at, :utc_datetime_usec)
      add(:inserted_at, :utc_datetime_usec, null: false, default: fragment("now()"))
      add(:updated_at, :utc_datetime_usec, null: false, default: fragment("now()"))
    end

    create_if_not_exists unique_index(:device_hardware_entities, [:device_uid, :entity_index],
                           name: :device_hardware_entities_device_entity_uidx,
                           prefix: @prefix
                         )

    create_if_not_exists index(:device_hardware_entities, [:device_uid, :entity_class],
                           name: :device_hardware_entities_device_class_idx,
                           prefix: @prefix
                         )

    create_if_not_exists index(:device_hardware_entities, [:serial_number],
                           name: :device_hardware_entities_serial_idx,
                           prefix: @prefix
                         )

    create_if_not_exists table(:device_hardware_resources, primary_key: false, prefix: @prefix) do
      add(:id, :uuid, primary_key: true, null: false, default: fragment("gen_random_uuid()"))
      add(:device_uid, :text, null: false)
      add(:resource_key, :text, null: false)
      add(:name, :text, null: false)
      add(:category, :text, null: false, default: "tcam")
      add(:used, :float)
      add(:limit_value, :float)
      add(:utilization_pct, :float)
      add(:unit, :text)
      add(:status, :text, null: false, default: "ok")
      add(:metadata, :map, null: false, default: %{})
      add(:source, :text, null: false, default: "snmp")
      add(:last_observed_at, :utc_datetime_usec)
      add(:inserted_at, :utc_datetime_usec, null: false, default: fragment("now()"))
      add(:updated_at, :utc_datetime_usec, null: false, default: fragment("now()"))
    end

    create_if_not_exists unique_index(:device_hardware_resources, [:device_uid, :resource_key],
                           name: :device_hardware_resources_device_key_uidx,
                           prefix: @prefix
                         )

    create_if_not_exists index(:device_hardware_resources, [:device_uid, :category],
                           name: :device_hardware_resources_device_category_idx,
                           prefix: @prefix
                         )

    create_if_not_exists index(:device_hardware_resources, [:status],
                           name: :device_hardware_resources_status_idx,
                           prefix: @prefix
                         )

    execute("""
    DO $$
    BEGIN
      IF NOT EXISTS (
        SELECT 1 FROM pg_constraint c
        JOIN pg_class t ON t.oid = c.conrelid
        JOIN pg_namespace n ON n.oid = t.relnamespace
        WHERE n.nspname = '#{@prefix}' AND t.relname = 'device_hardware_resources'
          AND c.conname = 'device_hardware_resources_status_check'
      ) THEN
        ALTER TABLE #{@prefix}.device_hardware_resources
          ADD CONSTRAINT device_hardware_resources_status_check
          CHECK (status IN ('ok', 'warning', 'alert', 'unknown'));
      END IF;
    END $$;
    """)

    execute("""
    DO $$
    BEGIN
      IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = '#{@prefix}'
          AND table_name = 'ocsf_devices'
          AND column_name = 'uptime_seconds'
      ) THEN
        ALTER TABLE #{@prefix}.ocsf_devices
          ADD COLUMN uptime_seconds bigint;
      END IF;

      IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = '#{@prefix}'
          AND table_name = 'ocsf_devices'
          AND column_name = 'last_reboot_at'
      ) THEN
        ALTER TABLE #{@prefix}.ocsf_devices
          ADD COLUMN last_reboot_at timestamp without time zone;
      END IF;
    END $$;
    """)
  end

  def down do
    execute("ALTER TABLE #{@prefix}.ocsf_devices DROP COLUMN IF EXISTS last_reboot_at")
    execute("ALTER TABLE #{@prefix}.ocsf_devices DROP COLUMN IF EXISTS uptime_seconds")
    drop_if_exists(table(:device_hardware_resources, prefix: @prefix))
    drop_if_exists(table(:device_hardware_entities, prefix: @prefix))
    drop_if_exists(table(:device_sensors, prefix: @prefix))
    drop_if_exists(table(:device_transceivers, prefix: @prefix))
  end
end
