defmodule ServiceRadar.Repo.Migrations.AddWasmNcmConfigIngestion do
  @moduledoc """
  Adds schema support for provider-neutral Wasm NCM config ingestion
  (Proposal 9: `add-wasm-ncm-config-ingestion`):

  - Extends `transport_used` CHECK constraints on `network_config_revisions`
    and `network_config_captures` to allow `'external_ncm'` alongside
    `'ssh'`, `'telnet'`, `'gnmi'`, and `NULL`.
  - Adds `secrets_masked boolean NOT NULL DEFAULT false` and
    `external_revision_id text` (plus a partial lookup index) on
    `network_config_revisions`.
  - Adds `supersede_external_ncm boolean NOT NULL DEFAULT true` on
    `network_config_profiles` to prevent dual-source revision flapping during
    phased cut-over to native Chasm/gNMI polling.
  """
  use Ecto.Migration

  def up do
    schema = prefix() || "platform"

    drop_transport_checks(schema, "network_config_revisions")
    drop_transport_checks(schema, "network_config_captures")

    execute("""
    ALTER TABLE #{schema}.network_config_revisions
      ADD CONSTRAINT network_config_revisions_transport_used_check
        CHECK (transport_used IS NULL OR transport_used IN ('ssh', 'telnet', 'gnmi', 'external_ncm')),
      ADD COLUMN IF NOT EXISTS secrets_masked boolean NOT NULL DEFAULT false,
      ADD COLUMN IF NOT EXISTS external_revision_id text
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS network_config_revisions_device_kind_ext_rev_idx
      ON #{schema}.network_config_revisions (device_uid, config_kind, external_revision_id)
      WHERE external_revision_id IS NOT NULL
    """)

    execute("""
    ALTER TABLE #{schema}.network_config_captures
      ADD CONSTRAINT network_config_captures_transport_used_check
        CHECK (transport_used IS NULL OR transport_used IN ('ssh', 'telnet', 'gnmi', 'external_ncm')),
      ADD COLUMN IF NOT EXISTS secrets_masked boolean NOT NULL DEFAULT false,
      ADD COLUMN IF NOT EXISTS external_revision_id text
    """)

    execute("""
    UPDATE #{schema}.network_config_revisions r
    SET secrets_masked = true
    WHERE r.source IN ('opentext-nom', 'wasm:opentext-nom')
       OR EXISTS (
         SELECT 1
         FROM #{schema}.network_config_captures c
         WHERE c.revision_id = r.id
           AND c.source IN ('opentext-nom', 'wasm:opentext-nom')
       )
    """)

    execute("""
    UPDATE #{schema}.network_config_captures
    SET secrets_masked = true
    WHERE source IN ('opentext-nom', 'wasm:opentext-nom')
    """)

    execute("""
    ALTER TABLE #{schema}.network_config_profiles
      ADD COLUMN IF NOT EXISTS supersede_external_ncm boolean NOT NULL DEFAULT true
    """)
  end

  def down do
    raise Ecto.MigrationError,
          "AddWasmNcmConfigIngestion is irreversible once external_ncm revisions or captures exist. Restore from backup to roll back."
  end

  defp drop_transport_checks(schema, table) do
    execute("""
    DO $$
    DECLARE
      c record;
    BEGIN
      FOR c IN
        SELECT conname
        FROM pg_constraint
        WHERE conrelid = '#{schema}.#{table}'::regclass
          AND contype = 'c'
          AND pg_get_constraintdef(oid) LIKE '%transport_used%'
      LOOP
        EXECUTE format('ALTER TABLE %I.%I DROP CONSTRAINT %I', '#{schema}', '#{table}', c.conname);
      END LOOP;
    END
    $$;
    """)
  end
end
