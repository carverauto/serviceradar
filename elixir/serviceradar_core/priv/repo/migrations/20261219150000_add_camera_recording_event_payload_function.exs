defmodule ServiceRadar.Repo.Migrations.AddCameraRecordingEventPayloadFunction do
  @moduledoc """
  Moves the recording block event payload into one SQL function,
  `platform.camera_recording_event_payload(entry, kind)`, which the catalog
  trigger and `ServiceRadar.Camera.RecordingEventReplay` both call, so a live
  event and a replayed event cannot be built differently.

  The function returns NULL unless the entry is sealed, attached to a frozen
  block, not quarantined, and recording events are enabled. For
  `block.archive_verified` the entry must be verified, or, in any other archive
  state, its archive receipt must still be on record, proving the copy was
  verified once; such an event takes both times from the receipt's
  `verified_at`, because `archive_state_at` then records a later transition.
  The trigger keeps the transition rules: `block.cataloged` on insert or when
  the entry first gets a block, `block.archive_verified` when the archive state
  becomes verified, so it only ever builds verified payloads, which are
  unchanged. Replay also rebuilds the events of copies verified once and since
  deleted, lost or re-archived.

  The migration indexes `archived_at` over the entries replay selects.

  `down/0` restores the trigger function from `AddCameraRecordingEventOutbox`
  and drops the payload function and the index.
  """

  use Ecto.Migration

  def up do
    execute("""
    CREATE FUNCTION platform.camera_recording_event_payload(
      entry platform.camera_recording_catalog, kind text
    ) RETURNS jsonb
    LANGUAGE plpgsql STABLE SET search_path = pg_catalog AS $$
    DECLARE
      event jsonb;
      receipt_digest text;
      verified_time timestamp;
    BEGIN
      IF kind NOT IN ('block.cataloged', 'block.archive_verified') THEN
        RAISE EXCEPTION 'unknown recording event kind %', kind;
      END IF;

      IF entry.recording_block_id IS NULL OR entry.quarantine_reason IS NOT NULL OR
         entry.sealed_at IS NULL OR NOT EXISTS (
           SELECT 1 FROM platform.camera_recording_event_settings WHERE enabled
         ) THEN
        RETURN NULL;
      END IF;

      IF kind = 'block.archive_verified' AND entry.archive_state IS DISTINCT FROM 'verified' AND
         entry.nvr_archive_receipt_id IS NULL THEN
        RETURN NULL;
      END IF;

      -- Freeze only the public recording fields. Never serialize a row, descriptor or receipt.
      SELECT jsonb_build_object(
        'schema_version', 1, 'catalog_entry_id', entry.id, 'block_id', entry.recording_block_id,
        'camera_source_id', entry.camera_source_id, 'stream_profile_id', entry.stream_profile_id,
        'camera_name', left(coalesce(c.display_name, ''), 80), 'stream_name', left(coalesce(s.profile_name, ''), 80),
        'recorder_id', b.recorder_claim_id, 'policy_mode', p.mode,
        'run_id', CASE WHEN octet_length(entry.run_id) <= 128 THEN entry.run_id END,
        'run_id_oversized', coalesce(octet_length(entry.run_id) > 128, false),
        'clock_epoch', CASE WHEN octet_length(entry.clock_epoch) <= 128 THEN entry.clock_epoch END,
        'clock_epoch_oversized', coalesce(octet_length(entry.clock_epoch) > 128, false),
        'codec', CASE WHEN b.descriptor #>> '{format,codec}' LIKE 'avc1.%' THEN 'h264' ELSE 'other' END,
        'timeline_start_us', entry.timeline_start_us, 'timeline_end_us', entry.timeline_end_us,
        'time_basis', entry.time_basis, 'time_uncertainty_us', entry.time_uncertainty_us,
        'contiguous_with_previous', entry.contiguous_with_previous,
        'fragment_count', entry.fragment_count, 'media_bytes', entry.media_bytes,
        'init_sha256', entry.init_sha256, 'descriptor_sha256', entry.descriptor_sha256,
        'occurred_at', to_char(entry.sealed_at, 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
      ) INTO STRICT event
      FROM platform.camera_recording_blocks b
      LEFT JOIN platform.camera_sources c ON c.id = entry.camera_source_id
      LEFT JOIN platform.camera_stream_profiles s ON s.id = entry.stream_profile_id
      LEFT JOIN platform.camera_recording_policies p ON p.id = entry.policy_id
      WHERE b.id = entry.recording_block_id;

      -- Reserve room for the archive fields even when JSON escaping expands a label.
      IF octet_length(event::text) > 3700 THEN
        event := event || jsonb_build_object('camera_name', '', 'stream_name', '');
      END IF;

      IF kind = 'block.cataloged' THEN
        RETURN event || jsonb_build_object('event_type', 'block.cataloged');
      END IF;

      SELECT r.receipt_sha256, r.verified_at INTO receipt_digest, verified_time
      FROM platform.camera_nvr_archive_receipts r
      WHERE r.id = entry.nvr_archive_receipt_id AND r.storage_id = entry.storage_id
        AND r.block_key = entry.block_key AND r.archive_binding_id = entry.archive_binding_id
        AND (r.recording_block_id IS NULL OR r.recording_block_id = entry.recording_block_id);

      IF entry.archive_state <> 'verified' THEN
        IF verified_time IS NULL THEN
          RETURN NULL;
        END IF;

        RETURN event || jsonb_build_object(
          'event_type', 'block.archive_verified', 'receipt_sha256', receipt_digest,
          'occurred_at', to_char(verified_time, 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
          'verified_at', to_char(verified_time, 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
        );
      END IF;

      RETURN event || jsonb_build_object(
        'event_type', 'block.archive_verified', 'receipt_sha256', receipt_digest,
        'occurred_at', to_char(coalesce(entry.archive_state_at, entry.archived_at, verified_time),
                                'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
        'verified_at', to_char(coalesce(verified_time, entry.archived_at, entry.archive_state_at),
                                'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
      );
    END;
    $$
    """)

    execute("""
    CREATE OR REPLACE FUNCTION platform.capture_camera_recording_event() RETURNS trigger
    LANGUAGE plpgsql SET search_path = pg_catalog AS $$
    BEGIN
      IF TG_OP = 'INSERT' OR OLD.recording_block_id IS NULL THEN
        INSERT INTO platform.camera_recording_event_outbox(payload)
        SELECT payload FROM platform.camera_recording_event_payload(NEW, 'block.cataloged') AS payload
        WHERE payload IS NOT NULL;
      END IF;

      IF NEW.archive_state = 'verified' AND
         (TG_OP = 'INSERT' OR OLD.archive_state IS DISTINCT FROM 'verified') THEN
        INSERT INTO platform.camera_recording_event_outbox(payload)
        SELECT payload FROM platform.camera_recording_event_payload(NEW, 'block.archive_verified') AS payload
        WHERE payload IS NOT NULL;
      END IF;

      RETURN NEW;
    END;
    $$
    """)

    execute("""
    CREATE INDEX camera_recording_catalog_archive_replay_index
    ON platform.camera_recording_catalog (archived_at)
    WHERE archive_state = 'verified' OR nvr_archive_receipt_id IS NOT NULL
    """)
  end

  def down do
    execute("DROP INDEX platform.camera_recording_catalog_archive_replay_index")

    execute("""
    CREATE OR REPLACE FUNCTION platform.capture_camera_recording_event() RETURNS trigger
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

    execute(
      "DROP FUNCTION platform.camera_recording_event_payload(platform.camera_recording_catalog, text)"
    )
  end
end
