defmodule ServiceRadar.Repo.Migrations.ArchiveReplacedAdvisoryAssertions do
  @moduledoc """
  Records a package assertion in `advisory_package_assertion_history` when its
  content is replaced or it is removed.

  The loader used to copy every assertion of every advisory it wrote into the
  history. The generation is part of a history row's identity, so each run that
  rewrote an unchanged assertion added an identical copy.

  Only the generation, the row timestamps and the digest of the downloaded
  archive change without the statement changing, so they do not count as a
  replacement. The trigger is added without touching existing rows.
  """

  use Ecto.Migration

  def up do
    execute("""
    CREATE FUNCTION platform.archive_replaced_advisory_package_assertion()
    RETURNS trigger
    LANGUAGE plpgsql
    AS $$
    BEGIN
      INSERT INTO platform.advisory_package_assertion_history (
        assertion_key,
        advisory_ref,
        provider,
        feed_key,
        generation,
        cve_id,
        authority,
        source_kind,
        source_timestamp,
        disposition,
        statement_fingerprint,
        snapshot,
        recorded_at
      )
      VALUES (
        OLD.assertion_key,
        OLD.advisory_ref,
        OLD.provider,
        OLD.feed_key,
        OLD.generation,
        OLD.cve_id,
        OLD.authority,
        OLD.source_kind,
        OLD.source_timestamp,
        OLD.disposition,
        OLD.statement_fingerprint,
        (to_jsonb(OLD) - 'id') || jsonb_build_object(
          'source_timestamp', to_char(OLD.source_timestamp, 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
          'inserted_at', to_char(OLD.inserted_at, 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
          'updated_at', to_char(OLD.updated_at, 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
        ),
        OLD.updated_at
      )
      ON CONFLICT (assertion_key, generation, content_sha256) DO NOTHING;

      RETURN NULL;
    END;
    $$
    """)

    execute("""
    CREATE TRIGGER advisory_package_assertions_archive_update
    AFTER UPDATE ON platform.advisory_package_assertions
    FOR EACH ROW
    WHEN (
      (to_jsonb(OLD) - '{generation,inserted_at,updated_at}'::text[])
        #- '{raw,archive_sha256}'
      IS DISTINCT FROM
      (to_jsonb(NEW) - '{generation,inserted_at,updated_at}'::text[])
        #- '{raw,archive_sha256}'
    )
    EXECUTE FUNCTION platform.archive_replaced_advisory_package_assertion()
    """)

    # Trigger depth 0 is a statement that removes the assertion itself. Deleting
    # a whole advisory cascades here from its foreign key and keeps no history.
    execute("""
    CREATE TRIGGER advisory_package_assertions_archive_delete
    AFTER DELETE ON platform.advisory_package_assertions
    FOR EACH ROW
    WHEN (pg_trigger_depth() = 0)
    EXECUTE FUNCTION platform.archive_replaced_advisory_package_assertion()
    """)

    execute(
      "COMMENT ON TABLE platform.advisory_package_assertion_history IS " <>
        "'Replaced and removed package assertions; never an authoritative matcher input'"
    )
  end

  def down do
    execute(
      "DROP TRIGGER advisory_package_assertions_archive_delete ON platform.advisory_package_assertions"
    )

    execute(
      "DROP TRIGGER advisory_package_assertions_archive_update ON platform.advisory_package_assertions"
    )

    execute("DROP FUNCTION platform.archive_replaced_advisory_package_assertion()")

    execute(
      "COMMENT ON TABLE platform.advisory_package_assertion_history IS " <>
        "'Append-only normalized assertion provenance; never an authoritative matcher input'"
    )
  end
end
