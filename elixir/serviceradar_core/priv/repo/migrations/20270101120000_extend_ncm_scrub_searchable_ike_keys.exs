defmodule ServiceRadar.Repo.Migrations.ExtendNcmScrubSearchableIkeKeys do
  @moduledoc """
  Extends `platform.ncm_scrub_searchable(text)` to scrub Cisco IOS/IOS-XE/ASA
  `crypto isakmp key` and `crypto ikev2` / `pre-shared-key` secrets in the
  generated `body_searchable` and `body_tsv` search projections while keeping
  `body` 100% verbatim. Recomputes stored generated columns on matching rows.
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

    # Force PostgreSQL to recompute GENERATED ALWAYS AS ... STORED columns on
    # rows whose verbatim body contains IKE/ISAKMP/pre-shared-key directives.
    execute("""
    UPDATE #{schema}.network_config_revisions
       SET body = body
     WHERE body ~* '(crypto[[:blank:]]+(?:isakmp[[:blank:]]+key|ikev2)|pre-shared-key)'
    """)

    execute("""
    UPDATE #{schema}.network_config_stanzas
       SET body = body
     WHERE body ~* '(crypto[[:blank:]]+(?:isakmp[[:blank:]]+key|ikev2)|pre-shared-key)'
    """)
  end

  def down do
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
  end
end
