defmodule ServiceRadar.Repo.Migrations.AddNcmCuePacksAndIr do
  @moduledoc """
  Adds CUE vendor projection packs (`platform.ncm_cue_packs`), secret-redacted
  device `#DeviceConfig` IR snapshots (`platform.ncm_device_ir_snapshots`), and
  implicit-default capture flags on NCM profiles and revisions.
  """
  use Ecto.Migration

  def up do
    schema = prefix() || "platform"

    execute("""
    ALTER TABLE #{schema}.network_config_profiles
      ADD COLUMN IF NOT EXISTS capture_implicit_defaults boolean NOT NULL DEFAULT false
    """)

    execute("""
    ALTER TABLE #{schema}.network_config_revisions
      ADD COLUMN IF NOT EXISTS includes_implicit_defaults boolean NOT NULL DEFAULT false
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS #{schema}.ncm_cue_packs (
      id uuid PRIMARY KEY DEFAULT uuidv7(),
      name text NOT NULL,
      pack_id text NOT NULL,
      version text NOT NULL,
      description text,
      vendor_syntax text NOT NULL,
      syntax_family text NOT NULL CHECK (syntax_family IN ('indent', 'brace', 'set', 'xml', 'json_ietf')),
      egress_format text NOT NULL DEFAULT 'cli' CHECK (egress_format IN ('cli', 'xml', 'json_ietf')),
      cue_sources jsonb NOT NULL DEFAULT '{}'::jsonb,
      manifest jsonb NOT NULL DEFAULT '{}'::jsonb,
      content_hash text NOT NULL,
      signature jsonb,
      signer_key_id text,
      signature_verified boolean NOT NULL DEFAULT false,
      builtin boolean NOT NULL DEFAULT false,
      enabled boolean NOT NULL DEFAULT true,
      active boolean NOT NULL DEFAULT false,
      installed_by_actor_id uuid,
      metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
      inserted_at timestamptz NOT NULL DEFAULT now(),
      updated_at timestamptz NOT NULL DEFAULT now()
    )
    """)

    execute("""
    CREATE UNIQUE INDEX IF NOT EXISTS ncm_cue_packs_pack_version_uidx
      ON #{schema}.ncm_cue_packs (pack_id, version)
    """)

    execute("""
    CREATE UNIQUE INDEX IF NOT EXISTS ncm_cue_packs_name_version_uidx
      ON #{schema}.ncm_cue_packs (name, version)
    """)

    execute("""
    CREATE UNIQUE INDEX IF NOT EXISTS ncm_cue_packs_active_vendor_syntax_uidx
      ON #{schema}.ncm_cue_packs (vendor_syntax, syntax_family)
      WHERE active = true
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS ncm_cue_packs_vendor_enabled_idx
      ON #{schema}.ncm_cue_packs (vendor_syntax, enabled)
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS #{schema}.ncm_device_ir_snapshots (
      id uuid PRIMARY KEY DEFAULT uuidv7(),
      device_uid text NOT NULL,
      revision_id uuid NOT NULL REFERENCES #{schema}.network_config_revisions(id) ON DELETE CASCADE,
      cue_pack_id uuid REFERENCES #{schema}.ncm_cue_packs(id) ON DELETE SET NULL,
      cue_pack_version text NOT NULL,
      config_kind text NOT NULL CHECK (config_kind IN ('running', 'startup', 'scoped_gnmi')),
      vendor_syntax text NOT NULL,
      syntax_family text NOT NULL CHECK (syntax_family IN ('indent', 'brace', 'set', 'xml', 'json_ietf')),
      content_hash text NOT NULL,
      ir_hash text NOT NULL,
      includes_implicit_defaults boolean NOT NULL DEFAULT false,
      ir_json jsonb NOT NULL DEFAULT '{}'::jsonb,
      unmodeled_stanzas jsonb NOT NULL DEFAULT '[]'::jsonb,
      external_dependencies jsonb NOT NULL DEFAULT '[]'::jsonb,
      hygiene_findings jsonb NOT NULL DEFAULT '[]'::jsonb,
      projected_at timestamptz NOT NULL DEFAULT now(),
      inserted_at timestamptz NOT NULL DEFAULT now(),
      updated_at timestamptz NOT NULL DEFAULT now()
    )
    """)

    execute("""
    CREATE UNIQUE INDEX IF NOT EXISTS ncm_device_ir_snapshots_rev_pack_uidx
      ON #{schema}.ncm_device_ir_snapshots (revision_id, cue_pack_id, cue_pack_version)
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS ncm_device_ir_snapshots_device_kind_time_idx
      ON #{schema}.ncm_device_ir_snapshots (device_uid, config_kind, projected_at DESC)
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS ncm_device_ir_snapshots_content_hash_idx
      ON #{schema}.ncm_device_ir_snapshots (content_hash)
    """)
  end

  def down do
    schema = prefix() || "platform"

    execute("DROP TABLE IF EXISTS #{schema}.ncm_device_ir_snapshots")
    execute("DROP TABLE IF EXISTS #{schema}.ncm_cue_packs")

    execute("""
    ALTER TABLE #{schema}.network_config_revisions
      DROP COLUMN IF EXISTS includes_implicit_defaults
    """)

    execute("""
    ALTER TABLE #{schema}.network_config_profiles
      DROP COLUMN IF EXISTS capture_implicit_defaults
    """)
  end
end
