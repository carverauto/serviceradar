defmodule ServiceRadar.Repo.Migrations.AddOcsfDevicesPassiveVisibilityIndexes do
  @moduledoc """
  Adds additive concurrent partial/expression indexes on `platform.ocsf_devices`
  for fleet-wide passive visibility rollups and SRQL filters on live rows:

    * GIN on `metadata -> 'dpi'`
    * B-tree on `metadata -> 'passive_fingerprint' -> 'tls' ->> 'ja4'`
    * B-tree on `metadata -> 'passive_fingerprint' -> 'ssh' ->> 'hassh'`
    * B-tree on `metadata ->> 'classification_source'`
    * B-tree on `metadata -> 'classification_chain' ->> 'confidence_tier'`
  """

  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  @indexes [
    {
      "ocsf_devices_dpi_gin_live_idx",
      """
      CREATE INDEX CONCURRENTLY IF NOT EXISTS ocsf_devices_dpi_gin_live_idx
      ON platform.ocsf_devices
      USING gin ((metadata -> 'dpi'))
      WHERE deleted_at IS NULL AND jsonb_typeof(metadata -> 'dpi') = 'object'
      """
    },
    {
      "ocsf_devices_ja4_live_idx",
      """
      CREATE INDEX CONCURRENTLY IF NOT EXISTS ocsf_devices_ja4_live_idx
      ON platform.ocsf_devices
      ((metadata -> 'passive_fingerprint' -> 'tls' ->> 'ja4'))
      WHERE deleted_at IS NULL AND (metadata -> 'passive_fingerprint' -> 'tls' ->> 'ja4') IS NOT NULL
      """
    },
    {
      "ocsf_devices_hassh_live_idx",
      """
      CREATE INDEX CONCURRENTLY IF NOT EXISTS ocsf_devices_hassh_live_idx
      ON platform.ocsf_devices
      ((metadata -> 'passive_fingerprint' -> 'ssh' ->> 'hassh'))
      WHERE deleted_at IS NULL AND (metadata -> 'passive_fingerprint' -> 'ssh' ->> 'hassh') IS NOT NULL
      """
    },
    {
      "ocsf_devices_classification_source_live_idx",
      """
      CREATE INDEX CONCURRENTLY IF NOT EXISTS ocsf_devices_classification_source_live_idx
      ON platform.ocsf_devices
      ((metadata ->> 'classification_source'))
      WHERE deleted_at IS NULL AND (metadata ->> 'classification_source') IS NOT NULL
      """
    },
    {
      "ocsf_devices_confidence_tier_live_idx",
      """
      CREATE INDEX CONCURRENTLY IF NOT EXISTS ocsf_devices_confidence_tier_live_idx
      ON platform.ocsf_devices
      ((metadata -> 'classification_chain' ->> 'confidence_tier'))
      WHERE deleted_at IS NULL AND (metadata -> 'classification_chain' ->> 'confidence_tier') IS NOT NULL
      """
    }
  ]

  def up do
    Enum.each(@indexes, fn {name, create_sql} ->
      case index_state(name) do
        :valid ->
          :ok

        :invalid ->
          execute("DROP INDEX CONCURRENTLY IF EXISTS platform.#{name}")
          execute(create_sql)

        :missing ->
          execute(create_sql)
      end
    end)
  end

  def down do
    Enum.each(Enum.reverse(@indexes), fn {name, _sql} ->
      execute("DROP INDEX CONCURRENTLY IF EXISTS platform.#{name}")
    end)
  end

  defp index_state(name) do
    %{rows: rows} =
      repo().query!(
        """
        SELECT COALESCE(i.indisvalid AND i.indisready AND i.indislive, false)
        FROM pg_class AS c
        JOIN pg_namespace AS n ON n.oid = c.relnamespace
        JOIN pg_index AS i ON i.indexrelid = c.oid
        WHERE n.nspname = 'platform' AND c.relname = $1
        """,
        [name]
      )

    case rows do
      [[true]] -> :valid
      [[false]] -> :invalid
      [] -> :missing
    end
  end
end
