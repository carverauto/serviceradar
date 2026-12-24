defmodule ServiceRadar.Repo.Migrations.AddSealedAtToArchiveVerifiedEvents do
  @moduledoc """
  Adds `sealed_at` to the payload of `block.archive_verified`.

  Its `occurred_at` is when the archive copy was verified, so the event did not
  say when the block was sealed, which is when `block.cataloged` was captured
  for it. A consumer that began reading at some time needs that to tell a block
  announced before then from one it missed.

  `up/0` and `down/0` replace the function from
  `AddCameraRecordingEventPayloadFunction`, with and without the field. Live
  and replayed events are both built by it. `block.cataloged` is unchanged: its
  `occurred_at` is the seal time.
  """

  use Ecto.Migration

  def up do
    replace_payload_function(
      ", 'sealed_at', to_char(entry.sealed_at, 'YYYY-MM-DD\"T\"HH24:MI:SS.US\"Z\"')"
    )
  end

  def down, do: replace_payload_function("")

  defp replace_payload_function(sealed_at) do
    execute("""
    CREATE OR REPLACE FUNCTION platform.camera_recording_event_payload(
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
          'event_type', 'block.archive_verified', 'receipt_sha256', receipt_digest#{sealed_at},
          'occurred_at', to_char(verified_time, 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
          'verified_at', to_char(verified_time, 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
        );
      END IF;

      RETURN event || jsonb_build_object(
        'event_type', 'block.archive_verified', 'receipt_sha256', receipt_digest#{sealed_at},
        'occurred_at', to_char(coalesce(entry.archive_state_at, entry.archived_at, verified_time),
                                'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
        'verified_at', to_char(coalesce(verified_time, entry.archived_at, entry.archive_state_at),
                                'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
      );
    END;
    $$
    """)
  end
end
