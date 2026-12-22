defmodule ServiceRadar.Repo.Migrations.AddCameraSourceLifecycle do
  @moduledoc """
  Camera source lifecycle (OpenSpec `add-camera-walls-and-dashboard-catalog`, design D1/D2).

    * `camera_sources` gains `missing_since`, `retired_at`, `retired_reason`,
      `retired_by` and `still_reported_at`. A source is retired when `retired_at`
      is set, missing when `missing_since` is set, active otherwise.
    * `camera_source_lifecycle_events` is append-only: a trigger refuses UPDATE
      and DELETE, and the foreign key refuses deleting a source that has events,
      so a retirement that is later undone still leaves its trace.
    * Soft-deleting a device retires its camera sources in the same statement, as
      `device_deleted`, with one event each; only an `operator_removed` source
      keeps its reason. A merge tombstone
      (`deleted_reason = 'merged'`) is not a deletion and retires nothing.
    * Sources whose device is already soft-deleted are retired by the backfill,
      with actor `migration`.
    * `device_cleanup_settings.camera_missing_grace_hours` is how long a camera that
      complete vendor snapshots omit stays missing before it retires as
      `vendor_removed` (default 24).
  """

  use Ecto.Migration

  @prefix "platform"

  def up do
    alter table(:camera_sources, prefix: @prefix) do
      add(:missing_since, :utc_datetime_usec)
      add(:retired_at, :utc_datetime_usec)
      add(:retired_reason, :text)
      add(:retired_by, :text)
      add(:still_reported_at, :utc_datetime_usec)
    end

    create(
      constraint(:camera_sources, :camera_sources_lifecycle_valid,
        check: """
        retired_reason IS NULL OR
          retired_reason IN ('device_deleted', 'vendor_removed', 'operator_removed')
        """,
        prefix: @prefix
      )
    )

    create(
      constraint(:camera_sources, :camera_sources_retired_fields_paired,
        check: "(retired_at IS NULL) = (retired_reason IS NULL)",
        prefix: @prefix
      )
    )

    create(
      constraint(:camera_sources, :camera_sources_retired_not_missing,
        check: "retired_at IS NULL OR missing_since IS NULL",
        prefix: @prefix
      )
    )

    create(
      index(:camera_sources, [:retired_at],
        name: "camera_sources_retired_at_idx",
        prefix: @prefix,
        where: "retired_at IS NOT NULL"
      )
    )

    create table(:camera_source_lifecycle_events, primary_key: false, prefix: @prefix) do
      add(:id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)

      add(
        :camera_source_id,
        references(:camera_sources,
          column: :id,
          name: "camera_source_lifecycle_events_camera_source_fkey",
          type: :uuid,
          prefix: @prefix,
          on_delete: :restrict
        ),
        null: false
      )

      add(:from_state, :text, null: false)
      add(:to_state, :text, null: false)
      add(:reason, :text)
      add(:actor, :text, null: false)

      add(:occurred_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create(
      constraint(:camera_source_lifecycle_events, :camera_source_lifecycle_events_valid,
        check: """
        from_state IN ('active', 'missing', 'retired') AND
        to_state IN ('active', 'missing', 'retired') AND
        btrim(actor) <> ''
        """,
        prefix: @prefix
      )
    )

    create(
      index(:camera_source_lifecycle_events, [:camera_source_id, :occurred_at],
        name: "camera_source_lifecycle_events_source_index",
        prefix: @prefix
      )
    )

    execute("""
    CREATE OR REPLACE FUNCTION #{@prefix}.camera_source_lifecycle_events_enforce_append_only()
    RETURNS trigger
    LANGUAGE plpgsql
    AS $$
    BEGIN
      RAISE EXCEPTION 'camera_source_lifecycle_events is append-only and cannot be modified or deleted'
        USING ERRCODE = 'check_violation',
              CONSTRAINT = 'camera_source_lifecycle_events_append_only';
    END;
    $$;
    """)

    execute("""
    CREATE TRIGGER camera_source_lifecycle_events_append_only_trigger
    BEFORE UPDATE OR DELETE ON #{@prefix}.camera_source_lifecycle_events
    FOR EACH ROW
    EXECUTE FUNCTION #{@prefix}.camera_source_lifecycle_events_enforce_append_only();
    """)

    # Retires the sources of one device that are not retired for a reason that
    # outranks the deletion (a vendor_removed source becomes device_deleted, so
    # only an operator device restore brings it back) and appends an event per
    # source. The backfill and the device trigger share it.
    execute("""
    CREATE OR REPLACE FUNCTION #{@prefix}.camera_sources_retire_for_device(
      p_device_uid text,
      p_actor text
    )
    RETURNS integer
    LANGUAGE plpgsql
    AS $$
    DECLARE
      retired_count integer;
    BEGIN
      WITH previous AS (
        SELECT id, missing_since, retired_at
        FROM #{@prefix}.camera_sources
        WHERE device_uid = p_device_uid
          AND (retired_at IS NULL OR retired_reason = 'vendor_removed')
        FOR UPDATE
      ),
      retired AS (
        UPDATE #{@prefix}.camera_sources AS cs
        SET retired_at = (now() AT TIME ZONE 'utc'),
            retired_reason = 'device_deleted',
            retired_by = p_actor,
            missing_since = NULL,
            updated_at = (now() AT TIME ZONE 'utc')
        FROM previous
        WHERE cs.id = previous.id
        RETURNING cs.id,
                  CASE
                    WHEN previous.retired_at IS NOT NULL THEN 'retired'
                    WHEN previous.missing_since IS NULL THEN 'active'
                    ELSE 'missing'
                  END AS from_state
      ),
      logged AS (
        INSERT INTO #{@prefix}.camera_source_lifecycle_events
          (camera_source_id, from_state, to_state, reason, actor)
        SELECT id, from_state, 'retired', 'device_deleted', p_actor
        FROM retired
        RETURNING 1
      )
      SELECT count(*) INTO retired_count FROM logged;

      RETURN retired_count;
    END;
    $$;
    """)

    execute("""
    CREATE OR REPLACE FUNCTION #{@prefix}.trg_ocsf_devices_retire_camera_sources()
    RETURNS trigger
    LANGUAGE plpgsql
    AS $$
    BEGIN
      PERFORM #{@prefix}.camera_sources_retire_for_device(
        NEW.uid,
        coalesce(nullif(btrim(NEW.deleted_by), ''), 'system')
      );

      RETURN NULL;
    END;
    $$;
    """)

    execute("""
    CREATE TRIGGER trg_ocsf_devices_retire_camera_sources
    AFTER UPDATE OF deleted_at ON #{@prefix}.ocsf_devices
    FOR EACH ROW
    WHEN (
      OLD.deleted_at IS NULL AND
      NEW.deleted_at IS NOT NULL AND
      NEW.deleted_reason IS DISTINCT FROM 'merged'
    )
    EXECUTE FUNCTION #{@prefix}.trg_ocsf_devices_retire_camera_sources();
    """)

    execute("""
    SELECT #{@prefix}.camera_sources_retire_for_device(d.uid, 'migration')
    FROM #{@prefix}.ocsf_devices AS d
    WHERE d.deleted_at IS NOT NULL
      AND d.deleted_reason IS DISTINCT FROM 'merged'
      AND EXISTS (
        SELECT 1 FROM #{@prefix}.camera_sources AS cs
        WHERE cs.device_uid = d.uid
          AND (cs.retired_at IS NULL OR cs.retired_reason = 'vendor_removed')
      );
    """)

    alter table(:device_cleanup_settings, prefix: @prefix) do
      add(:camera_missing_grace_hours, :integer, null: false, default: 24)
    end
  end

  def down do
    alter table(:device_cleanup_settings, prefix: @prefix) do
      remove(:camera_missing_grace_hours)
    end

    execute("""
    DROP TRIGGER IF EXISTS trg_ocsf_devices_retire_camera_sources ON #{@prefix}.ocsf_devices;
    """)

    execute("DROP FUNCTION IF EXISTS #{@prefix}.trg_ocsf_devices_retire_camera_sources();")
    execute("DROP FUNCTION IF EXISTS #{@prefix}.camera_sources_retire_for_device(text, text);")

    execute("""
    DROP TRIGGER IF EXISTS camera_source_lifecycle_events_append_only_trigger
    ON #{@prefix}.camera_source_lifecycle_events;
    """)

    execute(
      "DROP FUNCTION IF EXISTS #{@prefix}.camera_source_lifecycle_events_enforce_append_only();"
    )

    drop(table(:camera_source_lifecycle_events, prefix: @prefix))

    drop_if_exists(
      index(:camera_sources, [:retired_at], name: "camera_sources_retired_at_idx", prefix: @prefix)
    )

    for name <- [
          :camera_sources_retired_not_missing,
          :camera_sources_retired_fields_paired,
          :camera_sources_lifecycle_valid
        ] do
      drop_if_exists(constraint(:camera_sources, name, prefix: @prefix))
    end

    alter table(:camera_sources, prefix: @prefix) do
      remove(:still_reported_at)
      remove(:retired_by)
      remove(:retired_reason)
      remove(:retired_at)
      remove(:missing_since)
    end
  end
end
