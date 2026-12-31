defmodule ServiceRadar.Repo.Migrations.CreateRuntimeFeatureSettings do
  @moduledoc """
  Creates the singleton `platform.runtime_feature_settings` table and its
  AshPaperTrail version table `platform.runtime_feature_settings_versions`.

  All toggle override columns are nullable booleans:
    * `NULL` inherits the deployment's Helm/env bootstrap default.
    * `true` / `false` is an explicit database override authoritative across
      every `core-elx` and `web-ng` replica.

  Includes columns for all runtime toggle groups defined by
  `move-runtime-feature-toggles-to-settings-ui` so subsequent slices do not
  require additional migrations on this table.
  """
  use Ecto.Migration

  @prefix "platform"

  def up do
    execute("CREATE EXTENSION IF NOT EXISTS \"uuid-ossp\"")

    create_if_not_exists table(:runtime_feature_settings, primary_key: false, prefix: @prefix) do
      add(:key, :text, null: false, primary_key: true)
      add(:revision, :bigint, null: false, default: 1)

      # MCP
      add(:mcp_enabled, :boolean)
      add(:mcp_client_credentials_enabled, :boolean)

      # Remote Access
      add(:remote_access_ssh_enabled, :boolean)
      add(:remote_access_desktop_rdp_enabled, :boolean)
      add(:remote_access_app_enabled, :boolean)
      add(:remote_access_tcp_enabled, :boolean)
      add(:remote_access_browser_key_remember_enabled, :boolean)
      add(:remote_access_ssh_ca_signer_enabled, :boolean)
      add(:remote_access_ssh_host_key_skip_verify_enabled, :boolean)
      add(:remote_access_target_host_override_enabled, :boolean)
      add(:remote_access_target_port_override_enabled, :boolean)

      # Prefix tags & geo tag derivation
      add(:prefix_tag_enrichment_enabled, :boolean)
      add(:geo_tag_derivation_enabled, :boolean)

      # GeoIP
      add(:geolite_city_enabled, :boolean)

      # Artifact auto-sync
      add(:native_addon_auto_sync, :boolean)
      add(:first_party_plugin_auto_sync, :boolean)

      # Artifact retention
      add(:object_store_retention_enabled, :boolean)
      add(:object_store_retention_dry_run, :boolean)
      add(:dashboard_package_retention_enabled, :boolean)

      # Identity policy
      add(:sightings_only_mode, :boolean)
      add(:identity_promotion_enabled, :boolean)
      add(:identity_fingerprinting_enabled, :boolean)
      add(:topology_endpoint_identity_promotion_enabled, :boolean)

      # Catalog refresh
      add(:bumblebee_catalog_refresh_enabled, :boolean)

      add(:inserted_at, :utc_datetime_usec, null: false, default: fragment("now()"))
      add(:updated_at, :utc_datetime_usec, null: false, default: fragment("now()"))
    end

    execute("""
    DO $$
    BEGIN
      IF NOT EXISTS (
        SELECT 1
        FROM pg_constraint c
        JOIN pg_class t ON t.oid = c.conrelid
        JOIN pg_namespace n ON n.oid = t.relnamespace
        WHERE n.nspname = '#{@prefix}'
          AND t.relname = 'runtime_feature_settings'
          AND c.conname = 'runtime_feature_settings_singleton_key_check'
      ) THEN
        ALTER TABLE #{@prefix}.runtime_feature_settings
          ADD CONSTRAINT runtime_feature_settings_singleton_key_check
          CHECK (key = 'default');
      END IF;
    END $$;
    """)

    create_if_not_exists table(:runtime_feature_settings_versions,
                           primary_key: false,
                           prefix: @prefix
                         ) do
      add(:id, :uuid, null: false, default: fragment("uuid_generate_v7()"), primary_key: true)
      add(:version_action_type, :text, null: false)
      add(:version_action_name, :text, null: false)
      add(:version_action_inputs, :map, null: false, default: %{})
      add(:version_source_id, :text, null: false)
      add(:changes, :map, null: false, default: %{})
      add(:actor, :map)
      add(:actor_id, :text)
      add(:request_id, :text)
      add(:version_inserted_at, :utc_datetime_usec, null: false, default: fragment("now()"))
      add(:version_updated_at, :utc_datetime_usec, null: false, default: fragment("now()"))
    end

    create_if_not_exists(
      index(:runtime_feature_settings_versions, [:version_source_id], prefix: @prefix)
    )

    create_if_not_exists(
      index(:runtime_feature_settings_versions, [:version_inserted_at], prefix: @prefix)
    )
  end

  def down do
    drop_if_exists(table(:runtime_feature_settings_versions, prefix: @prefix))
    drop_if_exists(table(:runtime_feature_settings, prefix: @prefix))
  end
end
