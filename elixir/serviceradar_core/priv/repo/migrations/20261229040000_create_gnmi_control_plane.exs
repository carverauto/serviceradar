defmodule ServiceRadar.Repo.Migrations.CreateGnmiControlPlane do
  @moduledoc """
  Creates `platform.gnmi_profiles` and `platform.gnmi_target_assignments` for
  gNMI telemetry profile management, target compilation, and capabilities/sync
  observability.
  """

  use Ecto.Migration

  def up do
    execute("CREATE SCHEMA IF NOT EXISTS platform")

    create table(:gnmi_profiles, primary_key: false, prefix: "platform") do
      add(:id, :uuid, null: false, default: fragment("uuid_generate_v7()"), primary_key: true)
      add(:name, :text, null: false)
      add(:description, :text)
      add(:enabled, :boolean, null: false, default: true)
      add(:priority, :bigint, null: false, default: 100)
      add(:preset, :text, null: false, default: "standard_interface")
      add(:target_query, :text, null: false, default: "in:devices")
      add(:pool_id, :text, null: false, default: "pool-core-01")
      add(:partition_id, :text, null: false, default: "default")
      add(:port, :integer, null: false, default: 6030)
      add(:connection_mode, :text, null: false, default: "dial_in")
      add(:tls_mode, :text, null: false, default: "verified_tls")
      add(:require_alpn_h2, :boolean, null: false, default: true)
      add(:ca_pem_ref, :text, null: false, default: "platform-trust-roots")
      add(:server_name_override, :text)
      add(:sample_interval_seconds, :integer, null: false, default: 10)
      add(:heartbeat_interval_seconds, :integer, null: false, default: 60)
      add(:max_in_flight, :integer, null: false, default: 4)
      add(:subscriptions, {:array, :map}, null: false, default: fragment("'{}'::jsonb[]"))
      add(:metric_mappings, {:array, :map}, null: false, default: fragment("'{}'::jsonb[]"))

      add(
        :credential_secret_id,
        references(:network_credential_secrets,
          type: :uuid,
          prefix: "platform",
          on_delete: :restrict
        ),
        null: true
      )

      add(
        :credential_rule_id,
        references(:network_credential_rules,
          type: :uuid,
          prefix: "platform",
          on_delete: :restrict
        ),
        null: true
      )

      add(:revision, :bigint, null: false, default: 1)

      add(:inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create(
      unique_index(:gnmi_profiles, [:name],
        name: "gnmi_profiles_unique_name_index",
        prefix: "platform"
      )
    )

    create(
      index(:gnmi_profiles, [:enabled, :priority],
        name: "gnmi_profiles_enabled_priority_idx",
        prefix: "platform"
      )
    )

    create(
      index(:gnmi_profiles, [:credential_secret_id],
        name: "gnmi_profiles_credential_secret_idx",
        prefix: "platform"
      )
    )

    create(
      constraint(:gnmi_profiles, :gnmi_profiles_preset_check,
        check: "preset IN ('standard_interface', 'spectrum_x_roce', 'arista_sonic_optics', 'custom')",
        prefix: "platform"
      )
    )

    create(
      constraint(:gnmi_profiles, :gnmi_profiles_connection_mode_check,
        check: "connection_mode IN ('dial_in', 'dial_out_grpctunnel')",
        prefix: "platform"
      )
    )

    create(
      constraint(:gnmi_profiles, :gnmi_profiles_tls_mode_check,
        check: "tls_mode IN ('verified_tls', 'mtls', 'skip_verify')",
        prefix: "platform"
      )
    )

    create(
      constraint(:gnmi_profiles, :gnmi_profiles_bounds_check,
        check:
          "priority >= 0 AND port BETWEEN 1 AND 65535 AND sample_interval_seconds BETWEEN 1 AND 3600 AND heartbeat_interval_seconds BETWEEN 1 AND 86400 AND max_in_flight BETWEEN 1 AND 256 AND revision >= 1",
        prefix: "platform"
      )
    )

    create table(:gnmi_target_assignments, primary_key: false, prefix: "platform") do
      add(:id, :uuid, null: false, default: fragment("uuid_generate_v7()"), primary_key: true)

      add(
        :profile_id,
        references(:gnmi_profiles,
          type: :uuid,
          prefix: "platform",
          on_delete: :delete_all
        ),
        null: false
      )

      add(:device_uid, :text, null: false)
      add(:pool_id, :text, null: false)
      add(:partition_id, :text, null: false, default: "default")
      add(:endpoint, :text, null: false)
      add(:server_name, :text)
      add(:tunnel_target_id, :text)
      add(:connection_mode, :text, null: false, default: "dial_in")
      add(:block_id, :integer, null: false)
      add(:revision, :bigint, null: false, default: 1)
      add(:enabled, :boolean, null: false, default: true)

      add(
        :credential_secret_id,
        references(:network_credential_secrets,
          type: :uuid,
          prefix: "platform",
          on_delete: :restrict
        ),
        null: true
      )

      add(:credential_grant_id, :uuid)
      add(:grant_expires_at, :utc_datetime)
      add(:sync_status, :text, null: false, default: "pending")
      add(:last_update_at, :utc_datetime_usec)
      add(:last_puback_at, :utc_datetime_usec)
      add(:gap_count, :bigint, null: false, default: 0)
      add(:redacted_error, :text)
      add(:capabilities_cache, :map, null: false, default: fragment("'{}'::jsonb"))

      add(:inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:updated_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create(
      unique_index(:gnmi_target_assignments, [:pool_id, :device_uid],
        name: "gnmi_target_assignments_unique_pool_device_index",
        prefix: "platform"
      )
    )

    create(
      index(:gnmi_target_assignments, [:device_uid],
        name: "gnmi_target_assignments_device_uid_idx",
        prefix: "platform"
      )
    )

    create(
      index(:gnmi_target_assignments, [:credential_secret_id],
        name: "gnmi_target_assignments_credential_secret_idx",
        prefix: "platform"
      )
    )

    create(
      constraint(:gnmi_target_assignments, :gnmi_target_assignments_bounds_check,
        check:
          "block_id BETWEEN 0 AND 127 AND revision >= 1 AND gap_count >= 0 AND connection_mode IN ('dial_in', 'dial_out_grpctunnel') AND sync_status IN ('pending', 'synced', 'failed', 'disabled', 'draining')",
        prefix: "platform"
      )
    )
  end

  def down do
    drop(table(:gnmi_target_assignments, prefix: "platform"))
    drop(table(:gnmi_profiles, prefix: "platform"))
  end
end
