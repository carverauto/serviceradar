defmodule ServiceRadar.Repo.Migrations.AddOcsfDevicesDefaultListIndexes do
  @moduledoc """
  Adds concurrent partial and composite B-tree/GIN indexes for proven query
  hotspots across `platform.ocsf_devices`, `platform.oban_jobs`, and
  `platform.camera_recording_catalog`:

  - `ocsf_devices_availability_rank_live_idx`: immutable leading
    availability-rank expression matching `AVAILABILITY_RANK_SQL` in
    `rust/srql/src/query/devices/filters/merged_availability.rs`, so Postgres
    can Incremental Sort by the `STABLE` primary IP expression and `uid`
    instead of scanning and sorting the whole live table.
  - `ocsf_devices_live_last_seen_uid_idx`: `(last_seen_time DESC, uid ASC)`
    for `sort:last_seen:desc` over non-deleted, non-retired rows. Uses
    Postgres's default `DESC` (`NULLS FIRST`) ordering to match Diesel's
    `.desc()` emitted by `rust/srql/src/query/devices/order.rs`.
  - `ocsf_devices_live_first_seen_idx`: `(first_seen_time)` over live,
    non-retired rows for the collapsed new-device window counts query.
  - `ocsf_devices_normalized_macs_gin_idx`: GIN index on normalized MAC tokens
    over non-deleted rows with non-null `mac` (`WHERE deleted_at IS NULL AND
    mac IS NOT NULL`).
  - `oban_jobs_worker_state_completed_idx`: `(worker, state, completed_at DESC)`
    for completed-job history lookups.
  - `oban_jobs_worker_state_scheduled_idx`: `(worker, state, scheduled_at)`
    for active/self-scheduling `JobCatalog` lookups.
  - `camera_recording_catalog_playable_window_idx`: partial index for playable
    camera recording timeline window scans.

  All indexes are built `CONCURRENTLY` with DDL transactions and migration locks
  disabled; any index left invalid by an interrupted concurrent build is dropped
  and recreated.
  """

  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  @live_device_predicate "deleted_at IS NULL AND source_retired_at IS NULL"
  @availability_rank_expr "CASE availability_state WHEN 'available' THEN 0 WHEN 'unavailable' THEN 1 ELSE 2 END"

  @indexes [
    {"ocsf_devices_availability_rank_live_idx",
     """
     CREATE INDEX CONCURRENTLY IF NOT EXISTS ocsf_devices_availability_rank_live_idx
     ON platform.ocsf_devices ((#{@availability_rank_expr}), uid)
     WHERE #{@live_device_predicate}
     """},
    {"ocsf_devices_live_last_seen_uid_idx",
     """
     CREATE INDEX CONCURRENTLY IF NOT EXISTS ocsf_devices_live_last_seen_uid_idx
     ON platform.ocsf_devices (last_seen_time DESC, uid ASC)
     WHERE #{@live_device_predicate}
     """},
    {"ocsf_devices_live_first_seen_idx",
     """
     CREATE INDEX CONCURRENTLY IF NOT EXISTS ocsf_devices_live_first_seen_idx
     ON platform.ocsf_devices (first_seen_time)
     WHERE #{@live_device_predicate}
     """},
    {"ocsf_devices_normalized_macs_gin_idx",
     """
     CREATE INDEX CONCURRENTLY IF NOT EXISTS ocsf_devices_normalized_macs_gin_idx
     ON platform.ocsf_devices
     USING gin ((regexp_split_to_array(upper(translate(mac, ':-.', '')), '[,;[:space:]]+')))
     WHERE deleted_at IS NULL AND mac IS NOT NULL
     """},
    {"oban_jobs_worker_state_completed_idx",
     """
     CREATE INDEX CONCURRENTLY IF NOT EXISTS oban_jobs_worker_state_completed_idx
     ON platform.oban_jobs (worker, state, completed_at DESC)
     """},
    {"oban_jobs_worker_state_scheduled_idx",
     """
     CREATE INDEX CONCURRENTLY IF NOT EXISTS oban_jobs_worker_state_scheduled_idx
     ON platform.oban_jobs (worker, state, scheduled_at)
     """},
    {"camera_recording_catalog_playable_window_idx",
     """
     CREATE INDEX CONCURRENTLY IF NOT EXISTS camera_recording_catalog_playable_window_idx
     ON platform.camera_recording_catalog (camera_source_id, stream_profile_id, timeline_end_us, timeline_start_us)
     WHERE recording_block_id IS NOT NULL AND quarantine_reason IS NULL AND local_state <> 'quarantined'
     """}
  ]

  def up do
    Enum.each(@indexes, fn {name, create} ->
      case index_state(name) do
        :valid ->
          :ok

        :invalid ->
          execute("DROP INDEX CONCURRENTLY IF EXISTS platform.#{name}")
          execute(create)

        :missing ->
          execute(create)
      end
    end)
  end

  def down do
    @indexes
    |> Enum.reverse()
    |> Enum.each(fn {name, _create} ->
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
