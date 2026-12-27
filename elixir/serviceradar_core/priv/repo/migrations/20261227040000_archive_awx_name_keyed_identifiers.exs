defmodule ServiceRadar.Repo.Migrations.ArchiveAwxNameKeyedIdentifiers do
  @moduledoc """
  Archive retired name-keyed AWX integration identifiers (`awx:host:<name>`) and
  strip references from device metadata on live and soft-deleted devices.

  Moves rows from `platform.device_identifiers` to
  `platform.device_identifier_archive` with `archive_reason = 'awx_name_keyed'`
  (never deletes without provenance) and strips `awx:host:` values from
  `integration_id`, `integrationId`, `legacy_integration_ids`, and
  `legacyIntegrationIds` in `platform.ocsf_devices.metadata`, dropping keys
  that become empty.

  Idempotent. Merges, splits, and restores no devices.
  """
  use Ecto.Migration

  @archive_reason "awx_name_keyed"

  def up do
    schema = prefix() || "platform"
    Enum.each(archive_and_scrub_statements(schema), &execute/1)
  end

  def down do
    raise "cannot restore archived AWX name-keyed identifiers"
  end

  @doc false
  def archive_and_scrub_statements(schema) do
    [
      """
      CREATE TABLE IF NOT EXISTS #{schema}.device_identifier_archive (
        id bigint PRIMARY KEY,
        device_id text NOT NULL,
        identifier_type text NOT NULL,
        identifier_value text NOT NULL,
        partition text NOT NULL DEFAULT 'default',
        confidence text,
        source text,
        first_seen timestamptz,
        last_seen timestamptz,
        verified boolean NOT NULL DEFAULT false,
        metadata jsonb NOT NULL DEFAULT '{}',
        archived_at timestamptz NOT NULL DEFAULT timezone('utc', now()),
        archive_reason text NOT NULL DEFAULT ''
      )
      """,
      """
      INSERT INTO #{schema}.device_identifier_archive
        (id, device_id, identifier_type, identifier_value, partition, confidence,
         source, first_seen, last_seen, verified, metadata, archive_reason)
      SELECT id, device_id, identifier_type::text, identifier_value, partition,
             confidence::text, source, first_seen, last_seen, verified, metadata,
             '#{@archive_reason}'
      FROM #{schema}.device_identifiers
      WHERE identifier_type::text = 'integration_id'
        AND #{legacy_predicate("identifier_value")}
      ON CONFLICT (id) DO NOTHING
      """,
      """
      DELETE FROM #{schema}.device_identifiers
      WHERE identifier_type::text = 'integration_id'
        AND #{legacy_predicate("identifier_value")}
      """
    ] ++
      Enum.map(["integration_id", "integrationId"], fn key ->
        """
        UPDATE #{schema}.ocsf_devices
        SET metadata = metadata - '#{key}',
            modified_time = timezone('utc', now())
        WHERE jsonb_typeof(metadata->'#{key}') = 'string'
          AND #{legacy_predicate("metadata->>'#{key}'")}
        """
      end) ++
      Enum.map(["legacy_integration_ids", "legacyIntegrationIds"], fn key ->
        """
        WITH flagged AS (
          SELECT d.uid,
            (SELECT jsonb_agg(elem) FROM (
              SELECT elem
              FROM jsonb_array_elements(d.metadata->'#{key}') AS elem
              WHERE NOT (jsonb_typeof(elem) = 'string' AND #{legacy_predicate("elem #>> '{}'")})
            ) s) AS kept
          FROM #{schema}.ocsf_devices d
          WHERE jsonb_typeof(d.metadata->'#{key}') = 'array'
            AND EXISTS (
              SELECT 1
              FROM jsonb_array_elements(d.metadata->'#{key}') AS e
              WHERE jsonb_typeof(e) = 'string' AND #{legacy_predicate("e #>> '{}'")}
            )
        )
        UPDATE #{schema}.ocsf_devices d
        SET metadata = CASE WHEN flagged.kept IS NULL
                            THEN d.metadata - '#{key}'
                            ELSE jsonb_set(d.metadata, '{#{key}}', flagged.kept)
                       END,
            modified_time = timezone('utc', now())
        FROM flagged
        WHERE d.uid = flagged.uid
        """
      end)
  end

  @doc false
  def legacy_predicate(column) do
    "lower(btrim(#{column})) LIKE 'awx:host:%'"
  end

  @doc false
  def archive_reason, do: @archive_reason
end
