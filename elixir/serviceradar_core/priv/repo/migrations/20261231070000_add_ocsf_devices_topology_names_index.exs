defmodule ServiceRadar.Repo.Migrations.AddOcsfDevicesTopologyNamesIndex do
  @moduledoc """
  Adds a concurrent partial GIN index on `platform.ocsf_devices` covering the
  normalized full and short name tokens queried by
  `MapperResultsIngestor.topology_device_lookup_queries/5`:

    - `name`
    - `hostname`
    - `metadata ->> 'sys_name'`
    - `metadata ->> 'sysName'`

  Uses `btrim(..., E' \\t\\n\\r\\f\\x0b')` instead of `REGEXP_REPLACE` so the
  index expression is fast and matches the split indexed lookup query directly.
  """

  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  @index_name "ocsf_devices_topology_names_gin_idx"

  def up do
    create_sql = """
    CREATE INDEX CONCURRENTLY IF NOT EXISTS #{@index_name}
    ON platform.ocsf_devices
    USING gin ((
      ARRAY[
        lower(btrim(name, E' \\t\\n\\r\\f\\x0b')),
        split_part(lower(btrim(name, E' \\t\\n\\r\\f\\x0b')), '.', 1),
        lower(btrim(hostname, E' \\t\\n\\r\\f\\x0b')),
        split_part(lower(btrim(hostname, E' \\t\\n\\r\\f\\x0b')), '.', 1),
        lower(btrim(metadata->>'sys_name', E' \\t\\n\\r\\f\\x0b')),
        split_part(lower(btrim(metadata->>'sys_name', E' \\t\\n\\r\\f\\x0b')), '.', 1),
        lower(btrim(metadata->>'sysName', E' \\t\\n\\r\\f\\x0b')),
        split_part(lower(btrim(metadata->>'sysName', E' \\t\\n\\r\\f\\x0b')), '.', 1)
      ]
    ))
    WHERE deleted_at IS NULL
      AND (
        name IS NOT NULL
        OR hostname IS NOT NULL
        OR (metadata->>'sys_name') IS NOT NULL
        OR (metadata->>'sysName') IS NOT NULL
      )
    """

    case index_state(@index_name) do
      :valid ->
        :ok

      :invalid ->
        execute("DROP INDEX CONCURRENTLY IF EXISTS platform.#{@index_name}")
        execute(create_sql)

      :missing ->
        execute(create_sql)
    end
  end

  def down do
    execute("DROP INDEX CONCURRENTLY IF EXISTS platform.#{@index_name}")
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
