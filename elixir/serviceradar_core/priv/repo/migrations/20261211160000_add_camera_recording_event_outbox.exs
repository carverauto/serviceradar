defmodule ServiceRadar.Repo.Migrations.AddCameraRecordingEventOutbox do
  @moduledoc false
  use Ecto.Migration

  def up do
    create table(:camera_recording_event_settings, prefix: "platform", primary_key: false) do
      add :id, :boolean, primary_key: true, default: true
      add :enabled, :boolean, null: false, default: false
    end

    execute("ALTER TABLE platform.camera_recording_event_settings ADD CHECK (id)")
    execute("INSERT INTO platform.camera_recording_event_settings DEFAULT VALUES")

    create table(:camera_recording_event_outbox, prefix: "platform", primary_key: false) do
      add :id, :bigserial, primary_key: true
      add :payload, :map, null: false

      add :inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("timezone('UTC', now())")
    end

    execute("""
    ALTER TABLE platform.camera_recording_event_outbox
      ADD CONSTRAINT recording_event_wire_limit CHECK (octet_length(payload::text) <= 4096)
    """)

    execute("""
    CREATE FUNCTION platform.capture_camera_recording_event() RETURNS trigger
    LANGUAGE plpgsql SET search_path = pg_catalog AS $$
    DECLARE
      cataloged boolean;
      verified boolean;
      event jsonb;
      receipt_digest text;
      verified_time timestamp;
    BEGIN
      IF NEW.recording_block_id IS NULL OR NEW.quarantine_reason IS NOT NULL OR
         NEW.sealed_at IS NULL OR NOT EXISTS (
           SELECT 1 FROM platform.camera_recording_event_settings WHERE enabled
         ) THEN
        RETURN NEW;
      END IF;

      cataloged := TG_OP = 'INSERT' OR OLD.recording_block_id IS NULL;
      verified := NEW.archive_state = 'verified' AND
        (TG_OP = 'INSERT' OR OLD.archive_state IS DISTINCT FROM 'verified');
      IF NOT (cataloged OR verified) THEN RETURN NEW; END IF;

      -- Freeze only the public recording fields. Never serialize a row, descriptor or receipt.
      SELECT jsonb_build_object(
        'schema_version', 1, 'catalog_entry_id', NEW.id, 'block_id', NEW.recording_block_id,
        'camera_source_id', NEW.camera_source_id, 'stream_profile_id', NEW.stream_profile_id,
        'camera_name', left(coalesce(c.display_name, ''), 80), 'stream_name', left(coalesce(s.profile_name, ''), 80),
        'recorder_id', b.recorder_claim_id, 'policy_mode', p.mode,
        'run_id', CASE WHEN octet_length(NEW.run_id) <= 128 THEN NEW.run_id END,
        'run_id_oversized', coalesce(octet_length(NEW.run_id) > 128, false),
        'clock_epoch', CASE WHEN octet_length(NEW.clock_epoch) <= 128 THEN NEW.clock_epoch END,
        'clock_epoch_oversized', coalesce(octet_length(NEW.clock_epoch) > 128, false),
        'codec', CASE WHEN b.descriptor #>> '{format,codec}' LIKE 'avc1.%' THEN 'h264' ELSE 'other' END,
        'timeline_start_us', NEW.timeline_start_us, 'timeline_end_us', NEW.timeline_end_us,
        'time_basis', NEW.time_basis, 'time_uncertainty_us', NEW.time_uncertainty_us,
        'contiguous_with_previous', NEW.contiguous_with_previous,
        'fragment_count', NEW.fragment_count, 'media_bytes', NEW.media_bytes,
        'init_sha256', NEW.init_sha256, 'descriptor_sha256', NEW.descriptor_sha256,
        'occurred_at', to_char(NEW.sealed_at, 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
      ) INTO STRICT event
      FROM platform.camera_recording_blocks b
      LEFT JOIN platform.camera_sources c ON c.id = NEW.camera_source_id
      LEFT JOIN platform.camera_stream_profiles s ON s.id = NEW.stream_profile_id
      LEFT JOIN platform.camera_recording_policies p ON p.id = NEW.policy_id
      WHERE b.id = NEW.recording_block_id;

      -- Reserve room for the archive fields even when JSON escaping expands a label.
      IF octet_length(event::text) > 3700 THEN
        event := event || jsonb_build_object('camera_name', '', 'stream_name', '');
      END IF;

      IF cataloged THEN
        INSERT INTO platform.camera_recording_event_outbox(payload)
        VALUES (event || jsonb_build_object('event_type', 'block.cataloged'));
      END IF;

      IF verified THEN
        SELECT receipt_sha256, verified_at INTO receipt_digest, verified_time
        FROM platform.camera_nvr_archive_receipts
        WHERE id = NEW.nvr_archive_receipt_id AND storage_id = NEW.storage_id AND block_key = NEW.block_key
          AND archive_binding_id = NEW.archive_binding_id
          AND (recording_block_id IS NULL OR recording_block_id = NEW.recording_block_id);

        INSERT INTO platform.camera_recording_event_outbox(payload)
        VALUES (event || jsonb_build_object(
          'event_type', 'block.archive_verified', 'receipt_sha256', receipt_digest,
          'occurred_at', to_char(coalesce(NEW.archive_state_at, NEW.archived_at, verified_time),
                                  'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
          'verified_at', to_char(coalesce(verified_time, NEW.archived_at, NEW.archive_state_at),
                                  'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
        ));
      END IF;
      RETURN NEW;
    END;
    $$
    """)

    execute("""
    CREATE TRIGGER capture_camera_recording_event
    AFTER INSERT OR UPDATE OF recording_block_id, archive_state ON platform.camera_recording_catalog
    FOR EACH ROW EXECUTE FUNCTION platform.capture_camera_recording_event()
    """)
  end

  def down do
    execute("DROP TRIGGER capture_camera_recording_event ON platform.camera_recording_catalog")
    execute("DROP FUNCTION platform.capture_camera_recording_event()")
    drop table(:camera_recording_event_outbox, prefix: "platform")
    drop table(:camera_recording_event_settings, prefix: "platform")
  end
end
