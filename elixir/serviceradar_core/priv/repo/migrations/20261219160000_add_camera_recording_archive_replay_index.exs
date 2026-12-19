defmodule ServiceRadar.Repo.Migrations.AddCameraRecordingArchiveReplayIndex do
  @moduledoc """
  Indexes `archived_at` over the recording catalog entries that
  `ServiceRadar.Camera.RecordingEventReplay` selects for
  `block.archive_verified`: verified entries and entries whose archive receipt
  is still on record.

  The catalog is written continuously while cameras record and keeps its
  history, so the index is built `CONCURRENTLY`, which cannot run inside a
  transaction; hence a migration of its own with the DDL transaction and
  migration lock disabled. An interrupted concurrent build leaves an invalid
  index under this name, which `IF NOT EXISTS` would skip forever, so the next
  run drops an invalid index and rebuilds it.
  """

  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  @index "camera_recording_catalog_archive_replay_index"

  @create """
  CREATE INDEX CONCURRENTLY IF NOT EXISTS camera_recording_catalog_archive_replay_index
  ON platform.camera_recording_catalog (archived_at)
  WHERE archive_state = 'verified' OR nvr_archive_receipt_id IS NOT NULL
  """

  def up do
    case index_state(@index) do
      :valid ->
        :ok

      :invalid ->
        execute("DROP INDEX CONCURRENTLY IF EXISTS platform.#{@index}")
        execute(@create)

      :missing ->
        execute(@create)
    end
  end

  def down do
    execute("DROP INDEX CONCURRENTLY IF EXISTS platform.#{@index}")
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
