defmodule ServiceRadar.Repo.Migrations.DropRetiredAdvisoryFeedTables do
  @moduledoc """
  Drops the tables of the advisory feeds that core loaded itself before it used the
  vulnerability service, with the triggers, functions and sequence that only served them.

  Core no longer reads or writes any of them. Vulnerability assessments stay in
  `endpoint_vulnerability_assessments`, and the CVE ordinals of the exposure pipeline stay
  in `exposure_advisory_ordinals`; neither is touched here.

  `endpoint_vulnerability_matches` is kept, so only its foreign key to the dropped
  `vulnerability_advisories` goes. The credential bindings of the dropped feed definitions
  go too: their owner table no longer exists, and they would keep the credentials they
  name from being deleted.

  Every object is dropped by name and without CASCADE, so a dependency this migration does
  not know about makes it fail instead of taking another object with it. Tables go before
  the trigger functions that their own triggers use.

  A core of a release that still loaded advisory feeds can run during the rollout. Its feed
  jobs fail on the missing tables until it is replaced, and `RetiredFeedCleanupWorker`
  cancels the ones still queued.

  serviceradar:allow-startup-maintenance - the only DML deletes the credential bindings of
  the dropped feed definitions: one row per feed definition that had a credential, a few at
  most.
  """

  use Ecto.Migration

  # Referencing tables come before the tables they reference.
  @tables ~w(
    advisory_package_assertion_history
    advisory_package_assertions
    advisory_coordinates
    advisory_product_sets
    advisory_products
    vulnerability_advisories
    vulnerability_feed_snapshots
    vulnerability_feed_definitions
    advisory_feed_source_presence
    endpoint_vulnerability_advisory_changes
  )

  # Callers come before the functions they call.
  @functions [
    "endpoint_vulnerability_advisory_changed()",
    "endpoint_vulnerability_record_advisory_changes(uuid[], text[])",
    "archive_replaced_advisory_package_assertion()",
    "set_advisory_package_assertion_history_hash()",
    "sync_vulnerability_feed_secret_bindings()",
    "insert_vulnerability_feed_secret_bindings(uuid, text)",
    "trim_elixir_runtime_whitespace(text)"
  ]

  def up do
    execute("SET LOCAL lock_timeout = '5s'")

    execute("""
    DELETE FROM platform.network_credential_secret_bindings
    WHERE owner_kind = 'vulnerability_feed_definition'
    """)

    execute("""
    ALTER TABLE platform.endpoint_vulnerability_matches
      DROP CONSTRAINT IF EXISTS endpoint_vulnerability_matches_advisory_ref_fkey
    """)

    for table <- @tables do
      execute("DROP TABLE IF EXISTS platform.#{table}")
    end

    for function <- @functions do
      execute("DROP FUNCTION IF EXISTS platform.#{function}")
    end

    execute("DROP SEQUENCE IF EXISTS platform.advisory_feed_generation_seq")
  end

  def down do
    raise Ecto.MigrationError,
      message:
        "The advisory feed tables are not restored: their rows are gone and nothing reads " <>
          "them. Vulnerability data comes from the vulnerability service."
  end
end
