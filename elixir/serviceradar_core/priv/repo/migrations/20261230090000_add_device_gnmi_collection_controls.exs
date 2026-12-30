defmodule ServiceRadar.Repo.Migrations.AddDeviceGnmiCollectionControls do
  @moduledoc """
  Adds per-device gNMI collection overrides (`platform.gnmi_device_overrides`),
  enables standalone override assignments on `platform.gnmi_target_assignments`,
  and adds explicit nullable `metric_source` tracking on `platform.interface_settings`.
  """

  use Ecto.Migration

  @prefix "platform"

  def up do
    execute("CREATE SCHEMA IF NOT EXISTS #{@prefix}")

    create_if_not_exists table(:gnmi_device_overrides, primary_key: false, prefix: @prefix) do
      add(:id, :uuid, null: false, default: fragment("uuid_generate_v7()"), primary_key: true)
      add(:device_uid, :text, null: false)
      add(:mode, :text, null: false, default: "override")
      add(:enabled, :boolean, null: false, default: true)
      add(:preset, :text)
      add(:pool_id, :text)
      add(:partition_id, :text)
      add(:port, :integer)
      add(:connection_mode, :text)
      add(:tls_mode, :text)
      add(:require_alpn_h2, :boolean)
      add(:ca_pem_ref, :text)
      add(:server_name_override, :text)
      add(:sample_interval_seconds, :integer)
      add(:heartbeat_interval_seconds, :integer)
      add(:max_in_flight, :integer)
      add(:extra_subscriptions, {:array, :map}, null: false, default: fragment("'{}'::jsonb[]"))
      add(:extra_metric_mappings, {:array, :map}, null: false, default: fragment("'{}'::jsonb[]"))
      add(:interface_scope_mode, :text, null: false, default: "all")

      add(
        :credential_secret_id,
        references(:network_credential_secrets,
          type: :uuid,
          prefix: @prefix,
          on_delete: :restrict
        ),
        null: true
      )

      add(
        :credential_rule_id,
        references(:network_credential_rules,
          type: :uuid,
          prefix: @prefix,
          on_delete: :restrict
        ),
        null: true
      )

      add(:revision, :bigint, null: false, default: 1)
      add(:inserted_at, :timestamptz, null: false, default: fragment("now()"))
      add(:updated_at, :timestamptz, null: false, default: fragment("now()"))
    end

    create_if_not_exists(
      unique_index(:gnmi_device_overrides, [:device_uid],
        name: "gnmi_device_overrides_unique_device_uid_index",
        prefix: @prefix
      )
    )

    create_if_not_exists(
      index(:gnmi_device_overrides, [:credential_secret_id],
        name: "gnmi_device_overrides_credential_secret_idx",
        prefix: @prefix
      )
    )

    create_if_not_exists(
      index(:gnmi_device_overrides, [:credential_rule_id],
        name: "gnmi_device_overrides_credential_rule_idx",
        prefix: @prefix
      )
    )

    add_check_if_not_exists(
      "gnmi_device_overrides",
      "gnmi_device_overrides_mode_check",
      "mode IN ('override', 'standalone')"
    )

    add_check_if_not_exists(
      "gnmi_device_overrides",
      "gnmi_device_overrides_preset_check",
      "preset IS NULL OR preset IN ('standard_interface', 'spectrum_x_roce', 'arista_sonic_optics', 'custom')"
    )

    add_check_if_not_exists(
      "gnmi_device_overrides",
      "gnmi_device_overrides_connection_mode_check",
      "connection_mode IS NULL OR connection_mode IN ('dial_in', 'dial_out_grpctunnel')"
    )

    add_check_if_not_exists(
      "gnmi_device_overrides",
      "gnmi_device_overrides_tls_mode_check",
      "tls_mode IS NULL OR tls_mode IN ('verified_tls', 'mtls', 'skip_verify')"
    )

    add_check_if_not_exists(
      "gnmi_device_overrides",
      "gnmi_device_overrides_interface_scope_mode_check",
      "interface_scope_mode IN ('all', 'selected')"
    )

    add_check_if_not_exists(
      "gnmi_device_overrides",
      "gnmi_device_overrides_bounds_check",
      "(port IS NULL OR port BETWEEN 1 AND 65535) AND (sample_interval_seconds IS NULL OR sample_interval_seconds BETWEEN 1 AND 3600) AND (heartbeat_interval_seconds IS NULL OR heartbeat_interval_seconds BETWEEN 1 AND 86400) AND (max_in_flight IS NULL OR max_in_flight BETWEEN 1 AND 256) AND revision >= 1"
    )

    execute("""
    ALTER TABLE #{@prefix}.gnmi_target_assignments
      ALTER COLUMN profile_id DROP NOT NULL
    """)

    execute("""
    ALTER TABLE #{@prefix}.gnmi_target_assignments
      ADD COLUMN IF NOT EXISTS override_id uuid
        REFERENCES #{@prefix}.gnmi_device_overrides(id) ON DELETE SET NULL
    """)

    create_if_not_exists(
      index(:gnmi_target_assignments, [:override_id],
        name: "gnmi_target_assignments_override_id_idx",
        prefix: @prefix
      )
    )

    add_check_if_not_exists(
      "gnmi_target_assignments",
      "gnmi_target_assignments_source_present",
      "profile_id IS NOT NULL OR override_id IS NOT NULL"
    )

    execute("""
    ALTER TABLE #{@prefix}.interface_settings
      ADD COLUMN IF NOT EXISTS metric_source text
    """)

    add_check_if_not_exists(
      "interface_settings",
      "interface_settings_metric_source_check",
      "metric_source IS NULL OR metric_source IN ('snmp', 'sysmon', 'gnmi')"
    )

    create_if_not_exists(
      index(:interface_settings, [:device_id],
        where: "metric_source = 'gnmi'",
        name: "interface_settings_gnmi_source_idx",
        prefix: @prefix
      )
    )
  end

  def down do
    drop_if_exists(
      index(:interface_settings, [:device_id],
        name: "interface_settings_gnmi_source_idx",
        prefix: @prefix
      )
    )

    execute("""
    ALTER TABLE #{@prefix}.interface_settings
      DROP CONSTRAINT IF EXISTS interface_settings_metric_source_check
    """)

    execute("""
    ALTER TABLE #{@prefix}.interface_settings
      DROP COLUMN IF EXISTS metric_source
    """)

    execute("""
    ALTER TABLE #{@prefix}.gnmi_target_assignments
      DROP CONSTRAINT IF EXISTS gnmi_target_assignments_source_present
    """)

    drop_if_exists(
      index(:gnmi_target_assignments, [:override_id],
        name: "gnmi_target_assignments_override_id_idx",
        prefix: @prefix
      )
    )

    execute("DELETE FROM #{@prefix}.gnmi_target_assignments WHERE profile_id IS NULL")

    execute("""
    ALTER TABLE #{@prefix}.gnmi_target_assignments
      DROP COLUMN IF EXISTS override_id
    """)

    execute("""
    ALTER TABLE #{@prefix}.gnmi_target_assignments
      ALTER COLUMN profile_id SET NOT NULL
    """)

    drop_if_exists(table(:gnmi_device_overrides, prefix: @prefix))
  end

  defp add_check_if_not_exists(table, constraint_name, expression) do
    execute("""
    DO $$
    BEGIN
      IF NOT EXISTS (
        SELECT 1
        FROM pg_constraint c
        JOIN pg_class t ON t.oid = c.conrelid
        JOIN pg_namespace n ON n.oid = t.relnamespace
        WHERE n.nspname = '#{@prefix}'
          AND t.relname = '#{table}'
          AND c.conname = '#{constraint_name}'
      ) THEN
        ALTER TABLE #{@prefix}.#{table}
          ADD CONSTRAINT #{constraint_name} CHECK (#{expression});
      END IF;
    END $$;
    """)
  end
end
