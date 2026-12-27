defmodule ServiceRadar.Repo.Migrations.AddPassiveClassificationIndexes do
  @moduledoc """
  Adds partial expression and GIN indexes on `platform.ocsf_devices` to back
  SRQL passive asset classification filters (`device_class`, `purdue_level`,
  `observed_protocols`, and `classification_confidence`).
  """

  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  @live_predicate "deleted_at IS NULL AND COALESCE(is_active, true) = true AND source_retired_at IS NULL"

  @indexes [
    {"ocsf_devices_device_class_live_idx",
     """
     CREATE INDEX CONCURRENTLY IF NOT EXISTS ocsf_devices_device_class_live_idx
     ON platform.ocsf_devices ((metadata ->> 'device_class'))
     WHERE #{@live_predicate} AND metadata ? 'device_class'
     """},
    {"ocsf_devices_purdue_level_live_idx",
     """
     CREATE INDEX CONCURRENTLY IF NOT EXISTS ocsf_devices_purdue_level_live_idx
     ON platform.ocsf_devices ((metadata ->> 'purdue_level'))
     WHERE #{@live_predicate} AND metadata ? 'purdue_level'
     """},
    {"ocsf_devices_observed_protocols_gin_idx",
     """
     CREATE INDEX CONCURRENTLY IF NOT EXISTS ocsf_devices_observed_protocols_gin_idx
     ON platform.ocsf_devices USING gin ((metadata -> 'observed_protocols'))
     WHERE #{@live_predicate} AND jsonb_typeof(metadata -> 'observed_protocols') = 'array'
     """}
  ]

  def up do
    Enum.each(@indexes, fn {name, ddl} ->
      case index_state(name) do
        :valid ->
          :ok

        :invalid ->
          execute("DROP INDEX CONCURRENTLY IF EXISTS platform.#{name}")
          execute(ddl)

        :missing ->
          execute(ddl)
      end
    end)
  end

  def down do
    Enum.each(Enum.reverse(@indexes), fn {name, _ddl} ->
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
      [] -> :missing
      [[true]] -> :valid
      [[false]] -> :invalid
    end
  end
end
