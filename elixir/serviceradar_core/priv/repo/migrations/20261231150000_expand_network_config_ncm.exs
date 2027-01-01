defmodule ServiceRadar.Repo.Migrations.ExpandNetworkConfigNcm do
  @moduledoc """
  Extends network configuration management for Chasm-backed verbatim backups,
  chronological captures, decomposed stanzas, conditional pg_textsearch BM25
  search (with tsvector and pg_trgm fallback on scrubbed text), Command Scripts,
  Diagnostics, DBOS-style durable executions, and compliance policy packs.

  Stored configuration bodies stay 100% verbatim in both
  `platform.network_config_revisions.body` and
  `platform.network_config_stanzas.body` so rollbacks preserve full fidelity.
  Secret scrubbing is applied exclusively to the generated `body_searchable`
  and `body_tsv` search projections. Access is enforced via explicit RBAC
  permissions.
  """
  use Ecto.Migration

  def up do
    schema = prefix() || "platform"

    execute("""
    CREATE OR REPLACE FUNCTION #{schema}.ncm_scrub_searchable(input text)
    RETURNS text
    LANGUAGE sql
    IMMUTABLE
    STRICT
    AS $fn$
      WITH base AS (
        SELECT
                regexp_replace(
                  regexp_replace(
                    regexp_replace(
                      regexp_replace(
                        regexp_replace(
                          regexp_replace(
                            regexp_replace(
                              regexp_replace(
                                regexp_replace(
                                  regexp_replace(
                                    regexp_replace(
                                      regexp_replace(
                                        regexp_replace(
                                          input,
                                          '-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*?-----END [A-Z0-9 ]*PRIVATE KEY-----',
                                          '<redacted>',
                                          'g'
                                        ),
                                        '^([[:blank:]]*snmp-server[[:blank:]]+community[[:blank:]]+)(?:"[^"]*"|''[^'']*''|[^[:space:]]+)',
                                        '\\1<redacted>', 'gin'
                                      ),
                                      '^([[:blank:]]*snmp-server[[:blank:]]+host[[:blank:]]+[^[:space:]]+(?:[[:blank:]]+vrf[[:blank:]]+[^[:space:]]+)?(?:[[:blank:]]+(?:traps|informs))?(?:[[:blank:]]+version[[:blank:]]+(?:1|2c))?[[:blank:]]+)(?:"[^"]*"|''[^'']*''|[^[:space:]]+)',
                                      '\\1<redacted>', 'gin'
                                    ),
                                    '^([[:blank:]]*enable[[:blank:]]+(?:secret|password)(?:[[:blank:]]+(?:level[[:blank:]]+[0-9]+|0|5|7|8|9|md5|sha256|sha512|scrypt))*[[:blank:]]+).*$',
                                    '\\1<redacted>', 'gin'
                                  ),
                                  '^([[:blank:]]*username[[:blank:]]+[^[:space:]]+.*?\\y(?:secret|password)(?:[[:blank:]]+(?:0|5|7|8|9|md5|sha256|sha512|scrypt))?[[:blank:]]+)(?:"[^"]*"|''[^'']*''|[^[:space:]]+)',
                                  '\\1<redacted>', 'gin'
                                ),
                                '(\\y(?:ntp[[:blank:]]+authentication-key|message-digest-key)[[:blank:]]+[0-9]+[[:blank:]]+(?:md5|sha1|sha-1|sha256|sha-256|sha512|sha-512|hmac-md5|hmac-sha-1|hmac-sha-256|hmac-sha1|hmac-sha2-256|cmac-aes-128)[[:blank:]]+(?:(?:0|5|6|7|8|9)[[:blank:]]+)?)(?:"[^"]*"|''[^'']*''|[^[:space:];]+)',
                                '\\1<redacted>', 'gin'
                              ),
                              '(\\yauthentication[[:blank:]]+text[[:blank:]]+(?:(?:0|7)[[:blank:]]+)?)(?:"[^"]*"|''[^'']*''|[^[:space:];]+)',
                              '\\1<redacted>', 'gin'
                            ),
                            '^([[:blank:]]*(?:set[[:blank:]]+)?(?:service[[:blank:]]+)?snmp[[:blank:]]+community[[:blank:]]+)(?:"[^"]*"|''[^'']*''|[^[:space:]{;]+)',
                            '\\1<redacted>', 'gin'
                          ),
                          '^([[:blank:]]*community[[:blank:]]+)(?:"[^"]*"|''[^'']*''|[^[:space:]{;]+)(?=[[:blank:]]*\\{)',
                          '\\1<redacted>', 'gin'
                        ),
                        '(\\y(?:encrypted-password|plaintext-password|area-password|domain-password|hello-password|lsp-password|pre-shared-key|shared-secret|authentication-key|key-string|passphrase|password|secret)[[:blank:]]+(?:(?:0|5|6|7|8|9|md5|sha256|sha512|scrypt)[[:blank:]]+)?)(?:"[^"]*"|''[^'']*''|[^[:space:];]+)',
                        '\\1<redacted>', 'gin'
                      ),
                      '(\\y(?:tacacs-server|radius-server|server|ntp|authentication|host|peer).*?\\ykey[[:blank:]]+(?:(?:0|6|7)[[:blank:]]+)?)(?:"[^"]*"|''[^'']*''|[^[:space:];]+)',
                      '\\1<redacted>', 'gin'
                    ),
                    '^([[:blank:]]*key[[:blank:]]+(?:(?:0|5|6|7|8|9)[[:blank:]]+)?)(?:"[^"]*"|''[^'']*''|[^[:space:];]+)',
                    '\\1<redacted>', 'gin'
                  ),
                  '(\\y(?:password|secret|passphrase|pre-shared-key|preshared-key|private-key|shared-secret|wpa-pre-shared-key|wpa2-pre-shared-key|authentication-password|encryption-password)=)(?:"[^"]*"|''[^'']*''|[^[:space:]]+)',
                  '\\1<redacted>', 'gin'
                ) AS s
      )
      SELECT
        CASE
          WHEN base.s ~* ('(?:^|' || chr(10) || ')[[:blank:]]*/snmp[[:blank:]]+community(?:[[:space:]]|$)') THEN
            COALESCE(
              (
                WITH lines AS (
                  SELECT
                    ordinality AS ln,
                    line,
                    max(CASE WHEN line ~ '^[[:blank:]]*/' THEN ordinality END) OVER (ORDER BY ordinality) AS sec_ln
                  FROM unnest(string_to_array(base.s, chr(10))) WITH ORDINALITY AS t(line, ordinality)
                ),
                sections AS (
                  SELECT
                    ln,
                    line,
                    first_value(line) OVER (PARTITION BY sec_ln ORDER BY ln) AS sec_hdr
                  FROM lines
                )
                SELECT string_agg(
                  CASE
                    WHEN sec_hdr ~* '^[[:blank:]]*/snmp[[:blank:]]+community(?:[[:space:]]|$)' THEN
                      regexp_replace(line, '(\\yname=)(?:"[^"]*"|''[^'']*''|[^[:space:]]+)', '\\1<redacted>', 'gi')
                    ELSE line
                  END,
                  chr(10) ORDER BY ln
                )
                FROM sections
              ),
              ''
            )
          ELSE base.s
        END
      FROM base;
    $fn$;
    """)

    execute("DROP INDEX IF EXISTS #{schema}.network_config_revisions_device_hash_uidx")

    execute("""
    ALTER TABLE #{schema}.network_config_revisions
      ADD COLUMN IF NOT EXISTS last_verified_at timestamptz,
      ADD COLUMN IF NOT EXISTS stanza_count integer NOT NULL DEFAULT 0,
      ADD COLUMN IF NOT EXISTS vendor_syntax text NOT NULL DEFAULT 'unknown'
    """)

    execute("""
    DO $$
    BEGIN
      IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = '#{schema}'
          AND table_name = 'network_config_revisions'
          AND column_name = 'body_searchable'
      ) THEN
        ALTER TABLE #{schema}.network_config_revisions
          ADD COLUMN body_searchable text GENERATED ALWAYS AS (#{schema}.ncm_scrub_searchable(body)) STORED;
      END IF;

      IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = '#{schema}'
          AND table_name = 'network_config_revisions'
          AND column_name = 'body_tsv'
      ) THEN
        ALTER TABLE #{schema}.network_config_revisions
          ADD COLUMN body_tsv tsvector GENERATED ALWAYS AS (to_tsvector('simple', left(#{schema}.ncm_scrub_searchable(body), 262144))) STORED;
      END IF;
    END
    $$;
    """)

    execute("""
    CREATE UNIQUE INDEX IF NOT EXISTS network_config_revisions_device_kind_hash_uidx
      ON #{schema}.network_config_revisions (device_uid, config_kind, content_hash)
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS network_config_revisions_body_tsv_idx
      ON #{schema}.network_config_revisions USING gin (body_tsv)
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS #{schema}.network_config_captures (
      id                   uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      device_uid           text NOT NULL,
      config_kind          text NOT NULL CHECK (config_kind IN ('running', 'startup')),
      source               text NOT NULL,
      revision_id          uuid NOT NULL
        REFERENCES #{schema}.network_config_revisions(id) ON DELETE CASCADE,
      previous_revision_id uuid
        REFERENCES #{schema}.network_config_revisions(id) ON DELETE SET NULL,
      captured_at          timestamptz NOT NULL DEFAULT now(),
      changed              boolean NOT NULL DEFAULT true,
      lines_added          integer NOT NULL DEFAULT 0,
      lines_removed        integer NOT NULL DEFAULT 0,
      return_id            text,
      execution_target_id  uuid,
      metadata             jsonb NOT NULL DEFAULT '{}'::jsonb,
      inserted_at          timestamptz NOT NULL DEFAULT now(),
      updated_at           timestamptz NOT NULL DEFAULT now()
    )
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS network_config_captures_device_kind_time_idx
      ON #{schema}.network_config_captures (device_uid, config_kind, captured_at DESC)
    """)

    execute("""
    CREATE UNIQUE INDEX IF NOT EXISTS network_config_captures_return_id_uidx
      ON #{schema}.network_config_captures (return_id)
      WHERE return_id IS NOT NULL
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS #{schema}.network_config_stanzas (
      id                 uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      revision_id        uuid NOT NULL
        REFERENCES #{schema}.network_config_revisions(id) ON DELETE CASCADE,
      device_uid         text NOT NULL,
      stanza_kind        text NOT NULL,
      stanza_key         text NOT NULL,
      parent_stanza_key  text,
      ordinal            integer NOT NULL DEFAULT 0,
      line_start         integer NOT NULL,
      line_end           integer NOT NULL,
      body_hash          text NOT NULL,
      body               text NOT NULL,
      body_searchable    text GENERATED ALWAYS AS (#{schema}.ncm_scrub_searchable(body)) STORED,
      body_tsv           tsvector GENERATED ALWAYS AS (to_tsvector('simple', left(#{schema}.ncm_scrub_searchable(body), 262144))) STORED,
      facts              jsonb NOT NULL DEFAULT '{}'::jsonb,
      inserted_at        timestamptz NOT NULL DEFAULT now(),
      updated_at         timestamptz NOT NULL DEFAULT now()
    )
    """)

    execute("""
    CREATE UNIQUE INDEX IF NOT EXISTS network_config_stanzas_identity_uidx
      ON #{schema}.network_config_stanzas
      (revision_id, stanza_kind, COALESCE(parent_stanza_key, ''), stanza_key)
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS network_config_stanzas_device_kind_idx
      ON #{schema}.network_config_stanzas (device_uid, stanza_kind)
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS network_config_stanzas_body_tsv_idx
      ON #{schema}.network_config_stanzas USING gin (body_tsv)
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS #{schema}.network_config_profiles (
      id                    uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      name                  text NOT NULL,
      description           text,
      enabled               boolean NOT NULL DEFAULT true,
      target_query          text NOT NULL,
      vendor_syntax         text NOT NULL DEFAULT 'cisco_ios',
      config_kinds          text[] NOT NULL DEFAULT ARRAY['running']::text[],
      schedule_cron         text NOT NULL DEFAULT '0 */6 * * *',
      transport             text NOT NULL DEFAULT 'ssh' CHECK (transport IN ('ssh')),
      port                  integer NOT NULL DEFAULT 22,
      addon_agent_id        text,
      addon_instance        text,
      timeout_seconds       integer NOT NULL DEFAULT 60,
      credential_rule_id    uuid REFERENCES #{schema}.network_credential_rules(id) ON DELETE RESTRICT,
      last_run_at           timestamptz,
      metadata              jsonb NOT NULL DEFAULT '{}'::jsonb,
      inserted_at           timestamptz NOT NULL DEFAULT now(),
      updated_at            timestamptz NOT NULL DEFAULT now(),
      CONSTRAINT network_config_profiles_name_uidx UNIQUE (name)
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS #{schema}.ncm_scripts (
      id                    uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      name                  text NOT NULL,
      description           text,
      cli_template          text NOT NULL,
      variables             jsonb NOT NULL DEFAULT '[]'::jsonb,
      vendor_syntaxes       text[] NOT NULL DEFAULT ARRAY['cisco_ios']::text[],
      pre_backup            boolean NOT NULL DEFAULT true,
      post_backup           boolean NOT NULL DEFAULT true,
      approval_required     boolean NOT NULL DEFAULT true,
      rollback_on_failure   boolean NOT NULL DEFAULT false,
      timeout_seconds       integer NOT NULL DEFAULT 90,
      created_by_actor_id   uuid,
      metadata              jsonb NOT NULL DEFAULT '{}'::jsonb,
      inserted_at           timestamptz NOT NULL DEFAULT now(),
      updated_at            timestamptz NOT NULL DEFAULT now(),
      CONSTRAINT ncm_scripts_name_uidx UNIQUE (name)
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS #{schema}.ncm_diagnostics (
      id                    uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      name                  text NOT NULL,
      description           text,
      cli_template          text NOT NULL,
      variables             jsonb NOT NULL DEFAULT '[]'::jsonb,
      vendor_syntaxes       text[] NOT NULL DEFAULT ARRAY['cisco_ios']::text[],
      timeout_seconds       integer NOT NULL DEFAULT 60,
      created_by_actor_id   uuid,
      metadata              jsonb NOT NULL DEFAULT '{}'::jsonb,
      inserted_at           timestamptz NOT NULL DEFAULT now(),
      updated_at            timestamptz NOT NULL DEFAULT now(),
      CONSTRAINT ncm_diagnostics_name_uidx UNIQUE (name)
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS #{schema}.ncm_executions (
      id                         uuid PRIMARY KEY,
      kind                       text NOT NULL CHECK (kind IN ('script', 'diagnostic', 'backup', 'restore')),
      state                      text NOT NULL DEFAULT 'pending'
        CHECK (state IN ('pending', 'awaiting_approval', 'running', 'paused', 'completed', 'failed', 'cancelled')),
      script_id                  uuid REFERENCES #{schema}.ncm_scripts(id) ON DELETE SET NULL,
      diagnostic_id              uuid REFERENCES #{schema}.ncm_diagnostics(id) ON DELETE SET NULL,
      restore_revision_id        uuid REFERENCES #{schema}.network_config_revisions(id) ON DELETE SET NULL,
      target_query               text NOT NULL,
      vendor_syntax              text,
      runtime_variables          jsonb NOT NULL DEFAULT '{}'::jsonb,
      encrypted_secret_variables bytea,
      canary_count               integer NOT NULL DEFAULT 1 CHECK (canary_count >= 0),
      max_concurrency            integer NOT NULL DEFAULT 4 CHECK (max_concurrency >= 1 AND max_concurrency <= 64),
      rollback_on_failure        boolean NOT NULL DEFAULT false,
      requested_by_actor_id      uuid,
      approved_by_actor_id       uuid,
      approved_at                timestamptz,
      started_at                 timestamptz,
      completed_at               timestamptz,
      error_summary              text,
      metadata                   jsonb NOT NULL DEFAULT '{}'::jsonb,
      inserted_at                timestamptz NOT NULL DEFAULT now(),
      updated_at                 timestamptz NOT NULL DEFAULT now()
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS #{schema}.ncm_execution_versions (
      id                uuid PRIMARY KEY,
      version_action_type text NOT NULL,
      version_action_name text NOT NULL,
      version_source_id uuid NOT NULL REFERENCES #{schema}.ncm_executions(id) ON DELETE CASCADE,
      changes           jsonb NOT NULL DEFAULT '{}'::jsonb,
      version_inserted_at timestamp(6) without time zone NOT NULL DEFAULT (now() AT TIME ZONE 'utc'),
      version_updated_at timestamp(6) without time zone NOT NULL DEFAULT (now() AT TIME ZONE 'utc'),
      actor             jsonb,
      actor_id          text,
      request_id        text
    )
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS ncm_execution_versions_source_idx
      ON #{schema}.ncm_execution_versions (version_source_id, version_inserted_at DESC)
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS #{schema}.ncm_execution_targets (
      id                 uuid PRIMARY KEY,
      execution_id       uuid NOT NULL REFERENCES #{schema}.ncm_executions(id) ON DELETE CASCADE,
      device_uid         text NOT NULL,
      host               text,
      vendor_syntax      text NOT NULL DEFAULT 'cisco_ios',
      is_canary          boolean NOT NULL DEFAULT false,
      state              text NOT NULL DEFAULT 'pending'
        CHECK (state IN ('pending', 'pre_backup', 'executing', 'post_backup', 'verifying', 'completed', 'rolling_back', 'rolled_back', 'rollback_failed', 'failed')),
      return_id          text,
      attempt_count      integer NOT NULL DEFAULT 0 CHECK (attempt_count >= 0),
      pre_revision_id    uuid REFERENCES #{schema}.network_config_revisions(id) ON DELETE SET NULL,
      post_revision_id   uuid REFERENCES #{schema}.network_config_revisions(id) ON DELETE SET NULL,
      output_body        text,
      redacted_trace     text,
      last_error         text,
      next_run_at        timestamptz,
      started_at         timestamptz,
      completed_at       timestamptz,
      metadata           jsonb NOT NULL DEFAULT '{}'::jsonb,
      inserted_at        timestamptz NOT NULL DEFAULT now(),
      updated_at         timestamptz NOT NULL DEFAULT now()
    )
    """)

    execute("""
    CREATE UNIQUE INDEX IF NOT EXISTS ncm_execution_targets_exec_device_uidx
      ON #{schema}.ncm_execution_targets (execution_id, device_uid)
    """)

    execute("""
    CREATE UNIQUE INDEX IF NOT EXISTS ncm_execution_targets_return_id_uidx
      ON #{schema}.ncm_execution_targets (return_id)
      WHERE return_id IS NOT NULL
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS ncm_execution_targets_state_next_run_idx
      ON #{schema}.ncm_execution_targets (state, next_run_at)
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS #{schema}.network_config_compliance_packs (
      id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      name            text NOT NULL,
      description     text,
      vendor_syntaxes text[] NOT NULL DEFAULT ARRAY[]::text[],
      rules           jsonb NOT NULL DEFAULT '[]'::jsonb,
      enabled         boolean NOT NULL DEFAULT true,
      builtin         boolean NOT NULL DEFAULT false,
      inserted_at     timestamptz NOT NULL DEFAULT now(),
      updated_at      timestamptz NOT NULL DEFAULT now(),
      CONSTRAINT network_config_compliance_packs_name_uidx UNIQUE (name)
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS #{schema}.network_config_compliance_results (
      id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      pack_id         uuid NOT NULL REFERENCES #{schema}.network_config_compliance_packs(id) ON DELETE CASCADE,
      pack_name       text NOT NULL,
      device_uid      text NOT NULL,
      revision_id     uuid NOT NULL REFERENCES #{schema}.network_config_revisions(id) ON DELETE CASCADE,
      status          text NOT NULL CHECK (status IN ('compliant', 'non_compliant')),
      passed_count    integer NOT NULL DEFAULT 0,
      failed_count    integer NOT NULL DEFAULT 0,
      findings        jsonb NOT NULL DEFAULT '[]'::jsonb,
      evaluated_at    timestamptz NOT NULL DEFAULT now(),
      inserted_at     timestamptz NOT NULL DEFAULT now(),
      updated_at      timestamptz NOT NULL DEFAULT now(),
      CONSTRAINT network_config_compliance_results_pack_rev_uidx UNIQUE (pack_id, revision_id)
    )
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS network_config_compliance_results_device_idx
      ON #{schema}.network_config_compliance_results (device_uid, evaluated_at DESC)
    """)

    # Conditional pg_trgm + pg_textsearch BM25 indexes (text_config = 'simple').
    # Mirrors 20261220090000_create_docs_search_tables.exs and Ranking.ensure_bm25_indexes/0.
    execute("""
    DO $$
    DECLARE
      trgm_schema text;
    BEGIN
      SELECT n.nspname INTO trgm_schema
      FROM pg_extension e
      JOIN pg_namespace n ON n.oid = e.extnamespace
      WHERE e.extname = 'pg_trgm';

      IF trgm_schema IS NULL AND EXISTS (SELECT 1 FROM pg_available_extensions WHERE name = 'pg_trgm') THEN
        EXECUTE format('CREATE EXTENSION IF NOT EXISTS pg_trgm WITH SCHEMA %I', '#{schema}');
        SELECT n.nspname INTO trgm_schema
        FROM pg_extension e
        JOIN pg_namespace n ON n.oid = e.extnamespace
        WHERE e.extname = 'pg_trgm';
      END IF;

      IF trgm_schema IS NOT NULL THEN
        EXECUTE format(
          'CREATE INDEX IF NOT EXISTS network_config_revisions_body_trgm_idx ON %I.network_config_revisions USING gin (body_searchable %I.gin_trgm_ops)',
          '#{schema}',
          trgm_schema
        );
        EXECUTE format(
          'CREATE INDEX IF NOT EXISTS network_config_stanzas_body_trgm_idx ON %I.network_config_stanzas USING gin (body_searchable %I.gin_trgm_ops)',
          '#{schema}',
          trgm_schema
        );
      END IF;
    END
    $$;
    """)

    execute("""
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM pg_available_extensions WHERE name = 'pg_textsearch')
         AND current_setting('pg_textsearch.library_version', true) IS NOT NULL
      THEN
        CREATE EXTENSION IF NOT EXISTS pg_textsearch WITH SCHEMA #{schema};
      END IF;

      IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_textsearch') THEN
        CREATE INDEX IF NOT EXISTS network_config_revisions_body_bm25
          ON #{schema}.network_config_revisions USING bm25 (body_searchable) WITH (text_config = 'simple');
        CREATE INDEX IF NOT EXISTS network_config_stanzas_body_bm25
          ON #{schema}.network_config_stanzas USING bm25 (body_searchable) WITH (text_config = 'simple');
      END IF;
    EXCEPTION
      WHEN OTHERS THEN
        RAISE WARNING 'Network config BM25 indexes not created: %', SQLERRM;
    END
    $$;
    """)
  end

  def down do
    raise Ecto.MigrationError,
          "ExpandNetworkConfigNcm is irreversible: per-config_kind revisions cannot be safely collapsed back to (device_uid, content_hash). Restore from backup to roll back."
  end
end
