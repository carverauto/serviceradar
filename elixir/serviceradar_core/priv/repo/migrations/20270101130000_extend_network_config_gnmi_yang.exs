defmodule ServiceRadar.Repo.Migrations.ExtendNetworkConfigGnmiYang do
  @moduledoc """
  Extends network configuration management (Proposal 6) with multi-transport
  support (`ssh`, `telnet`, `gnmi`, `auto`), verified TLS/mTLS gNMI profiles
  with explicit `gnmi_write_enabled`, OpenConfig/YANG revision, capture, and
  stanza provenance (`config_format`, nullable `transport_used`, `yang_models`,
  `scope_paths`, `config_kind: scoped_gnmi`, `yang_path`), format-aware secret
  scrubbing in `platform.ncm_scrub_searchable(body)`, unified scripts and
  diagnostics (including `gnmi_origin`), durable mutating dispatch fencing on
  `ncm_execution_targets`, and independent `ncm_device_gnmi_capabilities`.
  """
  use Ecto.Migration

  def up do
    schema = prefix() || "platform"

    # 1. network_config_profiles: transport 'ssh'|'telnet'|'gnmi'|'auto' + verified TLS/mTLS gNMI settings.
    execute("""
    DO $$
    DECLARE
      c record;
    BEGIN
      FOR c IN
        SELECT conname
        FROM pg_constraint
        WHERE conrelid = '#{schema}.network_config_profiles'::regclass
          AND contype = 'c'
          AND pg_get_constraintdef(oid) LIKE '%transport%'
      LOOP
        EXECUTE format('ALTER TABLE %I.network_config_profiles DROP CONSTRAINT %I', '#{schema}', c.conname);
      END LOOP;
    END
    $$;
    """)

    execute("""
    ALTER TABLE #{schema}.network_config_profiles
      ADD CONSTRAINT network_config_profiles_transport_check
        CHECK (transport IN ('ssh', 'telnet', 'gnmi', 'auto')),
      ADD COLUMN IF NOT EXISTS gnmi_encoding text NOT NULL DEFAULT 'json_ietf'
        CHECK (gnmi_encoding IN ('json_ietf')),
      ADD COLUMN IF NOT EXISTS gnmi_origin text NOT NULL DEFAULT 'openconfig',
      ADD COLUMN IF NOT EXISTS gnmi_paths text[] NOT NULL DEFAULT ARRAY['/']::text[],
      ADD COLUMN IF NOT EXISTS gnmi_tls_mode text NOT NULL DEFAULT 'mtls'
        CHECK (gnmi_tls_mode IN ('mtls', 'tls')),
      ADD COLUMN IF NOT EXISTS gnmi_port integer
        CHECK (gnmi_port IS NULL OR (gnmi_port >= 1 AND gnmi_port <= 65535)),
      ADD COLUMN IF NOT EXISTS gnmi_server_name text,
      ADD COLUMN IF NOT EXISTS gnmi_write_enabled boolean NOT NULL DEFAULT false
    """)

    # 2. network_config_revisions: scoped_gnmi config_kind, config_format, nullable transport_used, yang_models, scope_paths.
    execute("""
    DO $$
    DECLARE
      c record;
    BEGIN
      FOR c IN
        SELECT conname
        FROM pg_constraint
        WHERE conrelid = '#{schema}.network_config_revisions'::regclass
          AND contype = 'c'
          AND pg_get_constraintdef(oid) LIKE '%config_kind%'
      LOOP
        EXECUTE format('ALTER TABLE %I.network_config_revisions DROP CONSTRAINT %I', '#{schema}', c.conname);
      END LOOP;
    END
    $$;
    """)

    execute("""
    ALTER TABLE #{schema}.network_config_revisions
      ADD CONSTRAINT network_config_revisions_config_kind_check
        CHECK (config_kind IN ('running', 'startup', 'scoped_gnmi')),
      ADD COLUMN IF NOT EXISTS config_format text NOT NULL DEFAULT 'cli_text'
        CHECK (config_format IN ('cli_text', 'yang_json_ietf', 'yang_json', 'yang_xml')),
      ADD COLUMN IF NOT EXISTS transport_used text
        CHECK (transport_used IS NULL OR transport_used IN ('ssh', 'telnet', 'gnmi')),
      ADD COLUMN IF NOT EXISTS yang_models jsonb NOT NULL DEFAULT '[]'::jsonb,
      ADD COLUMN IF NOT EXISTS scope_paths jsonb NOT NULL DEFAULT '[]'::jsonb
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS network_config_revisions_transport_format_idx
      ON #{schema}.network_config_revisions (transport_used, config_format)
    """)

    # 3. network_config_captures: scoped_gnmi config_kind + nullable transport_used + config_format.
    execute("""
    DO $$
    DECLARE
      c record;
    BEGIN
      FOR c IN
        SELECT conname
        FROM pg_constraint
        WHERE conrelid = '#{schema}.network_config_captures'::regclass
          AND contype = 'c'
          AND pg_get_constraintdef(oid) LIKE '%config_kind%'
      LOOP
        EXECUTE format('ALTER TABLE %I.network_config_captures DROP CONSTRAINT %I', '#{schema}', c.conname);
      END LOOP;
    END
    $$;
    """)

    execute("""
    ALTER TABLE #{schema}.network_config_captures
      ADD CONSTRAINT network_config_captures_config_kind_check
        CHECK (config_kind IN ('running', 'startup', 'scoped_gnmi')),
      ADD COLUMN IF NOT EXISTS transport_used text
        CHECK (transport_used IS NULL OR transport_used IN ('ssh', 'telnet', 'gnmi')),
      ADD COLUMN IF NOT EXISTS config_format text NOT NULL DEFAULT 'cli_text'
        CHECK (config_format IN ('cli_text', 'yang_json_ietf', 'yang_json', 'yang_xml'))
    """)

    # 4. network_config_stanzas: nullable yang_path + config_format + partial index.
    execute("""
    ALTER TABLE #{schema}.network_config_stanzas
      ADD COLUMN IF NOT EXISTS yang_path text,
      ADD COLUMN IF NOT EXISTS config_format text NOT NULL DEFAULT 'cli_text'
        CHECK (config_format IN ('cli_text', 'yang_json_ietf', 'yang_json', 'yang_xml'))
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS network_config_stanzas_device_yang_path_idx
      ON #{schema}.network_config_stanzas (device_uid, yang_path)
      WHERE yang_path IS NOT NULL
    """)

    # 5. ncm_scripts: execution_kind + gnmi_operations + mode payload checks.
    execute("""
    ALTER TABLE #{schema}.ncm_scripts
      ADD COLUMN IF NOT EXISTS execution_kind text NOT NULL DEFAULT 'cli_chasm'
        CHECK (execution_kind IN ('cli_chasm', 'gnmi_set', 'dual')),
      ADD COLUMN IF NOT EXISTS gnmi_operations jsonb NOT NULL DEFAULT '[]'::jsonb
    """)

    execute("""
    DO $$
    BEGIN
      IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conrelid = '#{schema}.ncm_scripts'::regclass
          AND conname = 'ncm_scripts_execution_kind_payload_chk'
      ) THEN
        ALTER TABLE #{schema}.ncm_scripts
          ADD CONSTRAINT ncm_scripts_execution_kind_payload_chk CHECK (
            (execution_kind = 'cli_chasm' AND btrim(cli_template) <> '')
            OR (execution_kind = 'gnmi_set' AND jsonb_typeof(gnmi_operations) = 'array' AND jsonb_array_length(gnmi_operations) > 0)
            OR (execution_kind = 'dual' AND btrim(cli_template) <> '' AND jsonb_typeof(gnmi_operations) = 'array' AND jsonb_array_length(gnmi_operations) > 0)
          );
      END IF;
    END
    $$;
    """)

    # 6. ncm_diagnostics: execution_kind + gnmi_origin/paths/data_type/encoding + mode payload checks.
    execute("""
    ALTER TABLE #{schema}.ncm_diagnostics
      ADD COLUMN IF NOT EXISTS execution_kind text NOT NULL DEFAULT 'cli_chasm'
        CHECK (execution_kind IN ('cli_chasm', 'gnmi_get', 'dual')),
      ADD COLUMN IF NOT EXISTS gnmi_origin text NOT NULL DEFAULT 'openconfig',
      ADD COLUMN IF NOT EXISTS gnmi_paths text[] NOT NULL DEFAULT ARRAY[]::text[],
      ADD COLUMN IF NOT EXISTS gnmi_data_type text NOT NULL DEFAULT 'CONFIG'
        CHECK (gnmi_data_type IN ('CONFIG', 'STATE', 'OPERATIONAL', 'ALL')),
      ADD COLUMN IF NOT EXISTS gnmi_encoding text NOT NULL DEFAULT 'json_ietf'
        CHECK (gnmi_encoding IN ('json_ietf'))
    """)

    execute("""
    DO $$
    BEGIN
      IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conrelid = '#{schema}.ncm_diagnostics'::regclass
          AND conname = 'ncm_diagnostics_execution_kind_payload_chk'
      ) THEN
        ALTER TABLE #{schema}.ncm_diagnostics
          ADD CONSTRAINT ncm_diagnostics_execution_kind_payload_chk CHECK (
            (execution_kind = 'cli_chasm' AND btrim(cli_template) <> '')
            OR (execution_kind = 'gnmi_get' AND cardinality(gnmi_paths) > 0)
            OR (execution_kind = 'dual' AND btrim(cli_template) <> '' AND cardinality(gnmi_paths) > 0)
          );
      END IF;
    END
    $$;
    """)

    # 7. ncm_execution_targets: transport_used, config_format, rollback_paths (jsonb), dispatch fence, indeterminate state.
    execute("""
    DO $$
    DECLARE
      c record;
    BEGIN
      FOR c IN
        SELECT conname
        FROM pg_constraint
        WHERE conrelid = '#{schema}.ncm_execution_targets'::regclass
          AND contype = 'c'
          AND pg_get_constraintdef(oid) LIKE '%state%'
      LOOP
        EXECUTE format('ALTER TABLE %I.ncm_execution_targets DROP CONSTRAINT %I', '#{schema}', c.conname);
      END LOOP;
    END
    $$;
    """)

    execute("""
    ALTER TABLE #{schema}.ncm_execution_targets
      ADD CONSTRAINT ncm_execution_targets_state_check
        CHECK (state IN ('pending', 'pre_backup', 'executing', 'post_backup', 'verifying', 'completed', 'rolling_back', 'rolled_back', 'rollback_failed', 'indeterminate', 'failed')),
      ADD COLUMN IF NOT EXISTS transport_used text
        CHECK (transport_used IS NULL OR transport_used IN ('ssh', 'telnet', 'gnmi')),
      ADD COLUMN IF NOT EXISTS config_format text
        CHECK (config_format IS NULL OR config_format IN ('cli_text', 'yang_json_ietf', 'yang_json', 'yang_xml')),
      ADD COLUMN IF NOT EXISTS rollback_paths jsonb NOT NULL DEFAULT '[]'::jsonb,
      ADD COLUMN IF NOT EXISTS dispatched_return_id text,
      ADD COLUMN IF NOT EXISTS dispatched_phase text
        CHECK (dispatched_phase IS NULL OR dispatched_phase IN ('executing', 'rolling_back')),
      ADD COLUMN IF NOT EXISTS dispatched_at timestamptz,
      ADD COLUMN IF NOT EXISTS reconciliation_snapshot_revision_id uuid
        REFERENCES #{schema}.network_config_revisions(id)
    """)

    # 8. ncm_device_gnmi_capabilities: independent NCM capability + config eligibility state.
    execute("""
    CREATE TABLE IF NOT EXISTS #{schema}.ncm_device_gnmi_capabilities (
      id                  uuid PRIMARY KEY DEFAULT uuidv7(),
      device_uid          text NOT NULL,
      endpoint            text,
      port                integer CHECK (port IS NULL OR (port >= 1 AND port <= 65535)),
      gnmi_version        text,
      supported_encodings text[] NOT NULL DEFAULT ARRAY[]::text[],
      supported_models    jsonb NOT NULL DEFAULT '[]'::jsonb,
      probe_status        text NOT NULL DEFAULT 'unprobed'
        CHECK (probe_status IN ('unprobed', 'succeeded', 'failed')),
      config_eligibility  text NOT NULL DEFAULT 'unverified'
        CHECK (config_eligibility IN ('unverified', 'read_verified', 'write_enabled')),
      read_verified       boolean NOT NULL DEFAULT false,
      write_enabled       boolean NOT NULL DEFAULT false,
      verified_origin     text,
      verified_paths      text[] NOT NULL DEFAULT ARRAY[]::text[],
      last_error          text,
      probed_at           timestamptz,
      inserted_at         timestamptz NOT NULL DEFAULT now(),
      updated_at          timestamptz NOT NULL DEFAULT now()
    )
    """)

    execute("""
    CREATE UNIQUE INDEX IF NOT EXISTS ncm_device_gnmi_capabilities_device_uid_uidx
      ON #{schema}.ncm_device_gnmi_capabilities (device_uid)
    """)

    # 9. Extend platform.ncm_scrub_searchable(input) with format-aware JSON/YANG, nested snapshot value, path-aware leaf, and IKE/ISAKMP/pre-shared-key scrubbing.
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
                                              '^([[:blank:]]*crypto[[:blank:]]+isakmp[[:blank:]]+key[[:blank:]]+(?:(?:0|6)[[:blank:]]+)?)(?:"[^"]*"|''[^'']*''|[^[:space:]]+)',
                                              '\\1<redacted>', 'gin'
                                            ),
                                            '^([[:blank:]]*(?:crypto[[:blank:]]+ikev2[[:blank:]]+.*?)?pre-shared-key(?:[[:blank:]]+(?:local|remote))?(?:[[:blank:]]+key)?(?:[[:blank:]]+(?:0|6|7|8|9))?[[:blank:]]+)(?:"[^"]*"|''[^'']*''|[^[:space:];]+)',
                                            '\\1<redacted>', 'gin'
                                          ),
                                          '("path"[[:space:]]*:[[:space:]]*"[^"]*/(?:[A-Za-z0-9_-]+:)?(?:auth-password|password|password-hashed|encrypted-password|plaintext-password|secret|secret-key|shared-secret|pre-shared-key|preshared-key|private-key|client-key|passphrase|key-string|authentication-key|authentication-password|encryption-password|md5-key|community|snmp-community|api-key|access-token|secret-access-key)"[^}]*"val_json(?:_ietf)?"[[:space:]]*:[[:space:]]*)"(?:\\\\.|[^"\\\\])*"',
                                          '\\1"<redacted>"', 'gi'
                                        ),
                                        '("prefix"[[:space:]]*:[[:space:]]*"[^"]*/(?:[A-Za-z0-9_-]+:)?(?:auth-password|password|password-hashed|encrypted-password|plaintext-password|secret|secret-key|shared-secret|pre-shared-key|preshared-key|private-key|client-key|passphrase|key-string|authentication-key|authentication-password|encryption-password|md5-key|community|snmp-community|api-key|access-token|secret-access-key)"[^}]*"path"[[:space:]]*:[[:space:]]*"/?"[^}]*"val_json(?:_ietf)?"[[:space:]]*:[[:space:]]*)"(?:\\\\.|[^"\\\\])*"',
                                        '\\1"<redacted>"', 'gi'
                                      ),
                                      '("(?:[A-Za-z0-9_-]+:)?(?:auth-password|password|password-hashed|encrypted-password|plaintext-password|secret|secret-key|shared-secret|pre-shared-key|preshared-key|private-key|client-key|passphrase|key-string|authentication-key|authentication-password|encryption-password|md5-key|community|snmp-community|api-key|access-token|secret-access-key)"[[:space:]]*:[[:space:]]*)"(?:\\\\.|[^"\\\\])*"',
                                      '\\1"<redacted>"', 'gi'
                                    ),
                                    '(\\\\"(?:[A-Za-z0-9_-]+:)?(?:auth-password|password|password-hashed|encrypted-password|plaintext-password|secret|secret-key|shared-secret|pre-shared-key|preshared-key|private-key|client-key|passphrase|key-string|authentication-key|authentication-password|encryption-password|md5-key|community|snmp-community|api-key|access-token|secret-access-key)\\\\"[[:space:]]*:[[:space:]]*)\\\\"(?:\\\\\\\\.|[^"\\\\])*\\\\"',
                                    '\\1\\"<redacted>\\"', 'gi'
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

    execute("""
    CREATE OR REPLACE FUNCTION #{schema}.ncm_scrub_searchable(input text, yang_path text)
    RETURNS text
    LANGUAGE sql
    IMMUTABLE
    AS $fn$
      SELECT
        CASE
          WHEN input IS NULL THEN NULL
          WHEN yang_path IS NOT NULL
           AND yang_path ~* '/(?:[A-Za-z0-9_-]+:)?(?:auth-password|password|password-hashed|encrypted-password|plaintext-password|secret|secret-key|shared-secret|pre-shared-key|preshared-key|private-key|client-key|passphrase|key-string|authentication-key|authentication-password|encryption-password|md5-key|community|snmp-community|api-key|access-token|secret-access-key)$'
            THEN '<redacted>'
          ELSE #{schema}.ncm_scrub_searchable(input)
        END;
    $fn$;
    """)

    execute("""
    ALTER TABLE #{schema}.network_config_stanzas
      DROP COLUMN IF EXISTS body_tsv,
      DROP COLUMN IF EXISTS body_searchable
    """)

    execute("""
    ALTER TABLE #{schema}.network_config_stanzas
      ADD COLUMN body_searchable text
        GENERATED ALWAYS AS (#{schema}.ncm_scrub_searchable(body, yang_path)) STORED,
      ADD COLUMN body_tsv tsvector
        GENERATED ALWAYS AS (
          to_tsvector('simple', left(#{schema}.ncm_scrub_searchable(body, yang_path), 262144))
        ) STORED
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS network_config_stanzas_body_tsv_idx
      ON #{schema}.network_config_stanzas USING gin (body_tsv)
    """)

    execute("""
    DO $$
    DECLARE
      trgm_schema text;
    BEGIN
      SELECT n.nspname INTO trgm_schema
      FROM pg_extension e
      JOIN pg_namespace n ON n.oid = e.extnamespace
      WHERE e.extname = 'pg_trgm';

      IF trgm_schema IS NOT NULL THEN
        EXECUTE format(
          'CREATE INDEX IF NOT EXISTS network_config_stanzas_body_trgm_idx ON %I.network_config_stanzas USING gin (body_searchable %I.gin_trgm_ops)',
          '#{schema}',
          trgm_schema
        );
      END IF;

      IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_textsearch') THEN
        CREATE INDEX IF NOT EXISTS network_config_stanzas_body_bm25
          ON #{schema}.network_config_stanzas USING bm25 (body_searchable) WITH (text_config = 'simple');
      END IF;
    EXCEPTION
      WHEN OTHERS THEN
        RAISE WARNING 'Network config stanza search index recreate warning: %', SQLERRM;
    END
    $$;
    """)

    # Recompute generated columns on existing revision rows whose verbatim body
    # contains IKE/ISAKMP/pre-shared-key directives or JSON/YANG secret fields.
    # (network_config_stanzas columns were dropped and re-added above.)
    execute("""
    UPDATE #{schema}.network_config_revisions
       SET body = body
     WHERE body ~* '(crypto[[:blank:]]+(?:isakmp[[:blank:]]+key|ikev2)|pre-shared-key|val_json|password|secret|community|api-key|access-token)'
    """)
  end

  def down do
    raise Ecto.MigrationError,
          "ExtendNetworkConfigGnmiYang is irreversible once gNMI/YANG revisions, scripts, or diagnostics exist. Restore from backup to roll back."
  end
end
