defmodule ServiceRadar.Repo.Migrations.CreateSnmpMibCatalogTables do
  @moduledoc """
  Creates the `platform.snmp_mib_*` tables for compiled SNMP MIB catalogs,
  modules, object metadata, operator uploads, and notification severity
  overrides (add-snmp-trap-engine-and-mib-library tasks 4.1, 5.4, 5.7).
  """

  use Ecto.Migration

  @prefix "platform"

  def up do
    create_catalogs_table()
    create_modules_table()
    create_objects_table()
    create_uploads_table()
    create_severity_overrides_table()
  end

  def down do
    drop_if_exists table(:snmp_mib_severity_overrides, prefix: @prefix)
    drop_if_exists table(:snmp_mib_uploads, prefix: @prefix)
    drop_if_exists table(:snmp_mib_objects, prefix: @prefix)
    drop_if_exists table(:snmp_mib_modules, prefix: @prefix)
    drop_if_exists table(:snmp_mib_catalogs, prefix: @prefix)
  end

  defp create_catalogs_table do
    create_if_not_exists table(:snmp_mib_catalogs, primary_key: false, prefix: @prefix) do
      add :id, :uuid, primary_key: true, null: false
      add :layer, :string, null: false
      add :version, :string, null: false
      add :sha256, :string, null: false
      add :detail_sha256, :string
      add :module_count, :integer, null: false, default: 0
      add :oid_count, :integer, null: false, default: 0
      add :byte_size, :bigint, null: false, default: 0
      add :status, :string, null: false, default: "staged"
      add :is_active, :boolean, null: false, default: false
      add :metadata, :map, null: false, default: %{}
      add :activated_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    create_if_not_exists unique_index(:snmp_mib_catalogs, [:layer],
                           where: "is_active = true",
                           name: :snmp_mib_catalogs_active_layer_uidx,
                           prefix: @prefix
                         )

    create_if_not_exists index(:snmp_mib_catalogs, [:layer, :sha256],
                           name: :snmp_mib_catalogs_layer_sha_idx,
                           prefix: @prefix
                         )

    ensure_check_constraint(
      "snmp_mib_catalogs",
      "snmp_mib_catalogs_valid_layer",
      "layer IN ('shipped', 'operator')"
    )

    ensure_check_constraint(
      "snmp_mib_catalogs",
      "snmp_mib_catalogs_valid_status",
      "status IN ('staged', 'active', 'superseded', 'failed')"
    )
  end

  defp create_modules_table do
    create_if_not_exists table(:snmp_mib_modules, primary_key: false, prefix: @prefix) do
      add :id, :uuid, primary_key: true, null: false

      add :catalog_id,
          references(:snmp_mib_catalogs, type: :uuid, on_delete: :delete_all, prefix: @prefix),
          null: false

      add :pack, :string, null: false
      add :name, :string, null: false
      add :file, :string, null: false, default: ""
      add :file_sha256, :string, null: false, default: ""
      add :revision, :string, null: false, default: ""
      add :organization, :text, null: false, default: ""
      add :contact, :text, null: false, default: ""
      add :description, :text, null: false, default: ""
      add :imports, {:array, :string}, null: false, default: []

      timestamps(type: :utc_datetime_usec)
    end

    create_if_not_exists unique_index(:snmp_mib_modules, [:catalog_id, :pack, :name],
                           name: :snmp_mib_modules_catalog_pack_name_uidx,
                           prefix: @prefix
                         )

    create_if_not_exists index(:snmp_mib_modules, [:catalog_id, :name],
                           name: :snmp_mib_modules_catalog_name_idx,
                           prefix: @prefix
                         )
  end

  defp create_objects_table do
    create_if_not_exists table(:snmp_mib_objects, primary_key: false, prefix: @prefix) do
      add :id, :uuid, primary_key: true, null: false

      add :catalog_id,
          references(:snmp_mib_catalogs, type: :uuid, on_delete: :delete_all, prefix: @prefix),
          null: false

      add :oid, :string, null: false
      add :parent_oid, :string
      add :name, :string, null: false
      add :module_name, :string, null: false, default: ""
      add :pack, :string, null: false, default: ""
      add :kind, :string, null: false, default: "node"
      add :status, :string, null: false, default: ""
      add :access, :string, null: false, default: ""
      add :syntax, :text, null: false, default: ""
      add :index_names, {:array, :string}, null: false, default: []
      add :description, :text, null: false, default: ""
      add :reference, :text, null: false, default: ""
      add :severity, :string
      add :display_hint, :string
      add :units, :string
      add :enumerations, :map, null: false, default: %{}
      add :notification_objects, {:array, :map}, null: false, default: []

      timestamps(type: :utc_datetime_usec)
    end

    create_if_not_exists unique_index(:snmp_mib_objects, [:catalog_id, :oid],
                           name: :snmp_mib_objects_catalog_oid_uidx,
                           prefix: @prefix
                         )

    create_if_not_exists index(:snmp_mib_objects, [:catalog_id, :parent_oid],
                           name: :snmp_mib_objects_catalog_parent_idx,
                           prefix: @prefix
                         )

    create_if_not_exists index(:snmp_mib_objects, [:catalog_id, :name],
                           name: :snmp_mib_objects_catalog_name_idx,
                           prefix: @prefix
                         )

    create_if_not_exists index(:snmp_mib_objects, [:catalog_id, :module_name],
                           name: :snmp_mib_objects_catalog_module_idx,
                           prefix: @prefix
                         )

    ensure_check_constraint(
      "snmp_mib_objects",
      "snmp_mib_objects_valid_kind",
      "kind IN ('node', 'scalar', 'table', 'row', 'column', 'notification', 'enterprise')"
    )
  end

  defp create_uploads_table do
    create_if_not_exists table(:snmp_mib_uploads, primary_key: false, prefix: @prefix) do
      add :id, :uuid, primary_key: true, null: false
      add :filename, :string, null: false
      add :sha256, :string, null: false
      add :status, :string, null: false, default: "pending"
      add :version, :bigint, null: false, default: 1
      add :module_count, :integer, null: false, default: 0
      add :oid_count, :integer, null: false, default: 0
      add :catalog_sha256, :string
      add :catalog_byte_size, :bigint, null: false, default: 0
      add :report, :map, null: false, default: %{}
      add :findings_summary, :map, null: false, default: %{}
      add :files, {:array, :map}, null: false, default: []
      add :uploaded_by_id, :uuid
      add :activated_at, :utc_datetime_usec
      add :error_message, :text

      timestamps(type: :utc_datetime_usec)
    end

    create_if_not_exists index(:snmp_mib_uploads, [:status, :inserted_at],
                           name: :snmp_mib_uploads_status_inserted_idx,
                           prefix: @prefix
                         )

    ensure_check_constraint(
      "snmp_mib_uploads",
      "snmp_mib_uploads_valid_status",
      "status IN ('pending', 'compiled', 'active', 'superseded', 'failed', 'removed')"
    )
  end

  defp create_severity_overrides_table do
    create_if_not_exists table(:snmp_mib_severity_overrides, primary_key: false, prefix: @prefix) do
      add :id, :uuid, primary_key: true, null: false
      add :oid, :string, null: false
      add :module_name, :string, null: false, default: ""
      add :notification_name, :string, null: false, default: ""
      add :severity, :string, null: false
      add :reason, :text
      add :updated_by_id, :uuid

      timestamps(type: :utc_datetime_usec)
    end

    create_if_not_exists unique_index(:snmp_mib_severity_overrides, [:oid],
                           name: :snmp_mib_severity_overrides_oid_uidx,
                           prefix: @prefix
                         )

    ensure_check_constraint(
      "snmp_mib_severity_overrides",
      "snmp_mib_severity_overrides_valid_severity",
      "severity IN ('informational', 'low', 'medium', 'high', 'critical', 'fatal')"
    )
  end

  defp ensure_check_constraint(table, name, expression) do
    execute(
      """
      DO $$
      BEGIN
        IF NOT EXISTS (
          SELECT 1
          FROM pg_constraint
          WHERE conname = '#{name}'
            AND conrelid = '#{@prefix}.#{table}'::regclass
        ) THEN
          ALTER TABLE #{@prefix}.#{table}
            ADD CONSTRAINT #{name} CHECK (#{expression});
        END IF;
      END $$;
      """,
      "ALTER TABLE #{@prefix}.#{table} DROP CONSTRAINT IF EXISTS #{name};"
    )
  end
end
