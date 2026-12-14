defmodule ServiceRadar.Repo.Migrations.AddCameraArchiveTotals do
  @moduledoc """
  Keeps what each archive destination holds and what moved per hour, so that no
  check has to add up every recording.

  `camera_archive_copy/1` says what one catalog entry contributes. The trigger,
  the rows filled in here and the daily recount all use it, so they cannot
  disagree about what counts.
  """
  use Ecto.Migration

  # Ranges and short lists that the figures need besides the totals.
  @indexes [
    # The oldest footage in a destination, for overwriting.
    camera_recording_catalog_oldest_footage_index:
      "(archive_binding_id, timeline_start_us, id) " <>
        "WHERE archive_state = 'verified' AND local_state <> 'quarantined'",
    # The oldest copies of one stream, whose retention can differ from another's.
    camera_recording_catalog_stream_age_index:
      "(camera_source_id, stream_profile_id, archived_at) " <>
        "WHERE archive_state = 'verified' AND local_state <> 'quarantined'",
    # What was recorded in the last hours, for local rates.
    camera_recording_catalog_sealed_index: "(sealed_at) WHERE local_state <> 'quarantined'",
    # Copies that need attention. Few, unless something is wrong.
    camera_recording_catalog_attention_index:
      "(archive_state, archive_state_at) " <>
        "WHERE archive_state IN ('deleting', 'missing', 'failed_terminal')",
    camera_recording_catalog_refused_index:
      "(archive_state) WHERE archive_last_error_class = 'blocked_by_provider'",
    # Quarantined blocks, and blocks a recorder is deleting.
    camera_recording_catalog_local_exception_index:
      "(local_state, local_state_at) WHERE local_state IN ('quarantined', 'reclaiming')",
    # A block covers seconds or minutes. A hold finds its blocks by start time
    # from ten minutes before it, and any longer block through this index.
    camera_recording_catalog_long_block_index:
      "(camera_source_id) WHERE timeline_end_us - timeline_start_us > 600000000"
  ]

  def up do
    # A receipt never changes, so its size is computed once, when it is written.
    execute("""
    CREATE FUNCTION platform.camera_archive_objects_bytes(objects jsonb[]) RETURNS bigint
    LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$
      SELECT COALESCE(sum((object->>'length')::bigint), 0)::bigint FROM unnest(objects) AS object
    $$
    """)

    execute("""
    ALTER TABLE platform.camera_nvr_archive_receipts
      ADD COLUMN archive_bytes bigint NOT NULL
        GENERATED ALWAYS AS (platform.camera_archive_objects_bytes(objects)) STORED,
      ADD COLUMN archive_objects integer NOT NULL
        GENERATED ALWAYS AS (cardinality(objects)) STORED
    """)

    # `cataloged` is false for receipts without a catalog entry. They come from
    # before the catalog and still use space; the daily recount maintains them.
    execute("""
    CREATE TABLE platform.camera_archive_totals (
      archive_binding_id uuid NOT NULL
        REFERENCES platform.camera_archive_bindings(id) ON DELETE CASCADE,
      camera_source_id uuid,
      stream_profile_id uuid,
      cataloged boolean NOT NULL,
      bytes bigint NOT NULL,
      objects bigint NOT NULL,
      copies bigint NOT NULL
    )
    """)

    execute("""
    CREATE UNIQUE INDEX camera_archive_totals_stream_index ON platform.camera_archive_totals
      (archive_binding_id, camera_source_id, stream_profile_id, cataloged) NULLS NOT DISTINCT
    """)

    execute("""
    CREATE TABLE platform.camera_archive_hours (
      archive_binding_id uuid NOT NULL
        REFERENCES platform.camera_archive_bindings(id) ON DELETE CASCADE,
      camera_source_id uuid,
      stream_profile_id uuid,
      hour timestamp NOT NULL,
      uploaded_bytes bigint NOT NULL,
      uploaded_objects bigint NOT NULL,
      uploaded_copies bigint NOT NULL,
      removed_bytes bigint NOT NULL,
      removed_objects bigint NOT NULL,
      removed_copies bigint NOT NULL,
      removed_for_space_bytes bigint NOT NULL,
      removed_by_operator_bytes bigint NOT NULL
    )
    """)

    execute("""
    CREATE UNIQUE INDEX camera_archive_hours_stream_index ON platform.camera_archive_hours
      (hour, archive_binding_id, camera_source_id, stream_profile_id) NULLS NOT DISTINCT
    """)

    # One row without conditions on the entry, so that PostgreSQL can inline it.
    # `uploaded_at` stays after the copy is deleted: it was uploaded all the same.
    execute("""
    CREATE FUNCTION platform.camera_archive_copy(entry platform.camera_recording_catalog)
    RETURNS TABLE (
      archive_binding_id uuid,
      bytes bigint,
      objects bigint,
      stored boolean,
      uploaded_at timestamp,
      removed_at timestamp
    )
    LANGUAGE sql STABLE PARALLEL SAFE ROWS 1 AS $$
      SELECT CASE WHEN entry.local_state = 'quarantined' THEN entry.quarantine_binding_id
                  ELSE entry.archive_binding_id END,
             COALESCE(
               receipt.archive_bytes,
               CASE WHEN entry.local_state = 'quarantined' THEN entry.quarantined_bytes END,
               entry.media_bytes,
               0
             ),
             COALESCE(
               receipt.archive_objects,
               CASE WHEN entry.local_state = 'quarantined' THEN 1 ELSE 3 END
             )::bigint,
             entry.archive_state IN ('verified', 'deleting'),
             CASE WHEN entry.archive_state IN ('verified', 'deleting', 'deleted')
                  THEN entry.archived_at END,
             CASE WHEN entry.archive_state = 'deleted' THEN entry.archive_state_at END
      FROM (SELECT 1) AS one
      LEFT JOIN platform.camera_nvr_archive_receipts AS receipt
        ON receipt.id = entry.nvr_archive_receipt_id
    $$
    """)

    execute("""
    CREATE FUNCTION platform.camera_archive_moves(entry platform.camera_recording_catalog)
    RETURNS TABLE (
      archive_binding_id uuid,
      hour timestamp,
      uploaded_bytes bigint,
      uploaded_objects bigint,
      uploaded_copies bigint,
      removed_bytes bigint,
      removed_objects bigint,
      removed_copies bigint,
      removed_for_space_bytes bigint,
      removed_by_operator_bytes bigint
    )
    LANGUAGE sql STABLE PARALLEL SAFE ROWS 2 AS $$
      SELECT copy.archive_binding_id,
             date_trunc('hour', move.at),
             move.uploaded * copy.bytes,
             move.uploaded * copy.objects,
             move.uploaded,
             (1 - move.uploaded) * copy.bytes,
             (1 - move.uploaded) * copy.objects,
             1 - move.uploaded,
             CASE WHEN entry.archive_deleted_reason = 'object_capacity'
                  THEN (1 - move.uploaded) * copy.bytes ELSE 0 END,
             CASE WHEN entry.archive_deleted_reason = 'operator'
                  THEN (1 - move.uploaded) * copy.bytes ELSE 0 END
      FROM platform.camera_archive_copy(entry) AS copy
      CROSS JOIN LATERAL (
        VALUES (copy.uploaded_at, 1::bigint), (copy.removed_at, 0::bigint)
      ) AS move (at, uploaded)
      WHERE move.at IS NOT NULL
    $$
    """)

    # What the old row counted is taken off and what the new one counts is added.
    # OLD is null on INSERT and NEW on DELETE, and a null entry has no binding.
    execute("""
    CREATE FUNCTION platform.camera_recording_catalog_keep_archive_totals() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      INSERT INTO platform.camera_archive_totals AS total
        (archive_binding_id, camera_source_id, stream_profile_id, cataloged, bytes, objects, copies)
      SELECT archive_binding_id, camera, stream, true,
             sum(sign * bytes), sum(sign * objects), sum(sign)
      FROM (
        SELECT -1 AS sign, OLD.camera_source_id AS camera, OLD.stream_profile_id AS stream, copy.*
        FROM platform.camera_archive_copy(OLD) AS copy
        UNION ALL
        SELECT 1, NEW.camera_source_id, NEW.stream_profile_id, copy.*
        FROM platform.camera_archive_copy(NEW) AS copy
      ) AS change
      WHERE stored AND archive_binding_id IS NOT NULL
      GROUP BY archive_binding_id, camera, stream
      HAVING sum(sign) <> 0 OR sum(sign * bytes) <> 0 OR sum(sign * objects) <> 0
      ON CONFLICT (archive_binding_id, camera_source_id, stream_profile_id, cataloged)
      DO UPDATE SET bytes = total.bytes + EXCLUDED.bytes,
                    objects = total.objects + EXCLUDED.objects,
                    copies = total.copies + EXCLUDED.copies;

      INSERT INTO platform.camera_archive_hours AS kept
        (hour, archive_binding_id, camera_source_id, stream_profile_id,
         uploaded_bytes, uploaded_objects, uploaded_copies,
         removed_bytes, removed_objects, removed_copies,
         removed_for_space_bytes, removed_by_operator_bytes)
      SELECT hour, archive_binding_id, camera, stream,
             sum(sign * uploaded_bytes), sum(sign * uploaded_objects), sum(sign * uploaded_copies),
             sum(sign * removed_bytes), sum(sign * removed_objects), sum(sign * removed_copies),
             sum(sign * removed_for_space_bytes), sum(sign * removed_by_operator_bytes)
      FROM (
        SELECT -1 AS sign, OLD.camera_source_id AS camera, OLD.stream_profile_id AS stream, move.*
        FROM platform.camera_archive_moves(OLD) AS move
        UNION ALL
        SELECT 1, NEW.camera_source_id, NEW.stream_profile_id, move.*
        FROM platform.camera_archive_moves(NEW) AS move
      ) AS change
      WHERE archive_binding_id IS NOT NULL
      GROUP BY hour, archive_binding_id, camera, stream
      HAVING sum(sign * (uploaded_copies + removed_copies)) <> 0
          OR sum(sign * uploaded_bytes) <> 0 OR sum(sign * uploaded_objects) <> 0
          OR sum(sign * removed_bytes) <> 0 OR sum(sign * removed_objects) <> 0
      ON CONFLICT (hour, archive_binding_id, camera_source_id, stream_profile_id)
      DO UPDATE SET
        uploaded_bytes = kept.uploaded_bytes + EXCLUDED.uploaded_bytes,
        uploaded_objects = kept.uploaded_objects + EXCLUDED.uploaded_objects,
        uploaded_copies = kept.uploaded_copies + EXCLUDED.uploaded_copies,
        removed_bytes = kept.removed_bytes + EXCLUDED.removed_bytes,
        removed_objects = kept.removed_objects + EXCLUDED.removed_objects,
        removed_copies = kept.removed_copies + EXCLUDED.removed_copies,
        removed_for_space_bytes = kept.removed_for_space_bytes + EXCLUDED.removed_for_space_bytes,
        removed_by_operator_bytes =
          kept.removed_by_operator_bytes + EXCLUDED.removed_by_operator_bytes;

      RETURN NULL;
    END;
    $$
    """)

    # A row outside these states counts nowhere, so most writes skip the function.
    execute("""
    CREATE TRIGGER camera_recording_catalog_archive_totals_insert
    AFTER INSERT ON platform.camera_recording_catalog
    FOR EACH ROW WHEN (NEW.archive_state IN ('verified', 'deleting', 'deleted'))
    EXECUTE FUNCTION platform.camera_recording_catalog_keep_archive_totals()
    """)

    execute("""
    CREATE TRIGGER camera_recording_catalog_archive_totals_delete
    AFTER DELETE ON platform.camera_recording_catalog
    FOR EACH ROW WHEN (OLD.archive_state IN ('verified', 'deleting', 'deleted'))
    EXECUTE FUNCTION platform.camera_recording_catalog_keep_archive_totals()
    """)

    execute("""
    CREATE TRIGGER camera_recording_catalog_archive_totals_update
    AFTER UPDATE ON platform.camera_recording_catalog
    FOR EACH ROW WHEN (
      (OLD.archive_state IN ('verified', 'deleting', 'deleted')
        OR NEW.archive_state IN ('verified', 'deleting', 'deleted'))
      AND (OLD.archive_state, OLD.archive_state_at, OLD.archive_deleted_reason, OLD.archived_at,
           OLD.local_state = 'quarantined', OLD.archive_binding_id, OLD.quarantine_binding_id,
           OLD.nvr_archive_receipt_id, OLD.media_bytes, OLD.quarantined_bytes,
           OLD.camera_source_id, OLD.stream_profile_id)
        IS DISTINCT FROM
          (NEW.archive_state, NEW.archive_state_at, NEW.archive_deleted_reason, NEW.archived_at,
           NEW.local_state = 'quarantined', NEW.archive_binding_id, NEW.quarantine_binding_id,
           NEW.nvr_archive_receipt_id, NEW.media_bytes, NEW.quarantined_bytes,
           NEW.camera_source_id, NEW.stream_profile_id)
    )
    EXECUTE FUNCTION platform.camera_recording_catalog_keep_archive_totals()
    """)

    # Creating the triggers blocks writers until this migration commits, so
    # nothing changes between the rows counted here and the first trigger.
    execute("""
    INSERT INTO platform.camera_archive_totals
      (archive_binding_id, camera_source_id, stream_profile_id, cataloged, bytes, objects, copies)
    SELECT copy.archive_binding_id, c.camera_source_id, c.stream_profile_id, true,
           sum(copy.bytes), sum(copy.objects), count(*)
    FROM platform.camera_recording_catalog AS c
    CROSS JOIN LATERAL platform.camera_archive_copy(c) AS copy
    WHERE copy.stored AND copy.archive_binding_id IS NOT NULL
    GROUP BY copy.archive_binding_id, c.camera_source_id, c.stream_profile_id
    UNION ALL
    SELECT r.archive_binding_id, NULL, NULL, false,
           sum(r.archive_bytes), sum(r.archive_objects), count(*)
    FROM platform.camera_nvr_archive_receipts AS r
    WHERE NOT EXISTS (
      SELECT 1 FROM platform.camera_recording_catalog AS c
      WHERE c.storage_id = r.storage_id AND c.block_key = r.block_key
    )
    GROUP BY r.archive_binding_id
    """)

    execute("""
    INSERT INTO platform.camera_archive_hours
      (hour, archive_binding_id, camera_source_id, stream_profile_id,
       uploaded_bytes, uploaded_objects, uploaded_copies,
       removed_bytes, removed_objects, removed_copies,
       removed_for_space_bytes, removed_by_operator_bytes)
    SELECT move.hour, move.archive_binding_id, c.camera_source_id, c.stream_profile_id,
           sum(uploaded_bytes), sum(uploaded_objects), sum(uploaded_copies),
           sum(removed_bytes), sum(removed_objects), sum(removed_copies),
           sum(removed_for_space_bytes), sum(removed_by_operator_bytes)
    FROM platform.camera_recording_catalog AS c
    CROSS JOIN LATERAL platform.camera_archive_moves(c) AS move
    WHERE move.archive_binding_id IS NOT NULL
      AND move.hour >= timezone('UTC', now()) - interval '40 days'
    GROUP BY move.hour, move.archive_binding_id, c.camera_source_id, c.stream_profile_id
    """)

    for {name, definition} <- @indexes do
      execute("CREATE INDEX #{name} ON platform.camera_recording_catalog #{definition}")
    end

    # Without it PostgreSQL expects a third of all blocks to be longer than ten
    # minutes, and prepares every look at a hold for reading them.
    execute("""
    CREATE STATISTICS platform.camera_recording_catalog_block_length
    ON (timeline_end_us - timeline_start_us) FROM platform.camera_recording_catalog
    """)

    execute("ANALYZE platform.camera_recording_catalog")

    # Reservations that did not become a recording.
    execute("""
    CREATE INDEX camera_recording_blocks_not_adopted_index
    ON platform.camera_recording_blocks (storage_id, reconciliation_state)
    WHERE reconciliation_state <> 'adopted'
    """)
  end

  def down do
    execute("DROP INDEX platform.camera_recording_blocks_not_adopted_index")
    execute("DROP STATISTICS platform.camera_recording_catalog_block_length")

    for {name, _definition} <- @indexes, do: execute("DROP INDEX platform.#{name}")

    for event <- ~w(insert delete update) do
      execute("""
      DROP TRIGGER camera_recording_catalog_archive_totals_#{event}
      ON platform.camera_recording_catalog
      """)
    end

    execute("DROP FUNCTION platform.camera_recording_catalog_keep_archive_totals()")

    execute(
      "DROP FUNCTION platform.camera_archive_moves(entry platform.camera_recording_catalog)"
    )

    execute("DROP FUNCTION platform.camera_archive_copy(entry platform.camera_recording_catalog)")
    execute("DROP TABLE platform.camera_archive_hours")
    execute("DROP TABLE platform.camera_archive_totals")

    execute("""
    ALTER TABLE platform.camera_nvr_archive_receipts
      DROP COLUMN archive_bytes, DROP COLUMN archive_objects
    """)

    execute("DROP FUNCTION platform.camera_archive_objects_bytes(objects jsonb[])")
  end
end
