defmodule ServiceRadar.Repo.Migrations.BackfillRecordingCatalogRunIds do
  @moduledoc """
  Sets `run_id` on sealed recording catalog entries that the reconciler adopted
  without one, and queues a new `block.cataloged` event for each repaired entry.

  A run is one recorder claim epoch, so a sealed block's `run_id` is its clock
  epoch. The live recorders always set it. `RecordingBlocks.freeze_historical`
  and `adopt_rotated_block` left it NULL until the catalog writer started taking
  it from the descriptor. Their `block.cataloged` events went out without a run,
  and a consumer that requires one rejected them. Every such entry is a real
  recording, so each one is repaired and announced again, whenever it was
  recorded.

  An entry is repaired when it has a frozen block, is not quarantined, has a
  clock epoch and has no `run_id`. The same statement sets `run_id` to the clock
  epoch and inserts the event for exactly the rows it changed. The catalog
  trigger emits events only for an insert or a new `recording_block_id`, so this
  migration builds the payload itself, field for field as
  `platform.capture_camera_recording_event()` does. It follows the trigger's rules too:
  an event is queued only for a sealed entry while recording events are enabled.
  Each event gets its own outbox row id, which the relay uses as the message id,
  so these events are not deduplicated against the originals.

  serviceradar:allow-startup-maintenance - the UPDATE touches only catalog
  entries written by the reconciler before this fix, which no longer creates
  them, and the INSERT adds one outbox row per entry it repairs. Each batch of
  500 rows commits on its own. A repaired entry no longer matches, so a rerun
  or a resumed run repairs nothing twice and queues no duplicate event.

  `down/0` is a no-op: a repaired `run_id` is the value the writer now stores,
  and the queued events may already have been delivered.
  """

  use Ecto.Migration

  @disable_ddl_transaction true

  @batch_size 500

  @repair_batch """
  WITH batch AS (
    SELECT id
    FROM platform.camera_recording_catalog
    WHERE run_id IS NULL
      AND clock_epoch IS NOT NULL
      AND recording_block_id IS NOT NULL
      AND quarantine_reason IS NULL
    ORDER BY id
    LIMIT $1
    FOR UPDATE
  ),
  repaired AS (
    UPDATE platform.camera_recording_catalog AS entry
    SET run_id = entry.clock_epoch
    FROM batch
    WHERE entry.id = batch.id
    RETURNING entry.*
  ),
  events AS (
    SELECT repaired.sealed_at, repaired.id, jsonb_build_object(
      'schema_version', 1, 'catalog_entry_id', repaired.id, 'block_id', repaired.recording_block_id,
      'camera_source_id', repaired.camera_source_id, 'stream_profile_id', repaired.stream_profile_id,
      'camera_name', left(coalesce(c.display_name, ''), 80),
      'stream_name', left(coalesce(s.profile_name, ''), 80),
      'recorder_id', b.recorder_claim_id, 'policy_mode', p.mode,
      'run_id', CASE WHEN octet_length(repaired.run_id) <= 128 THEN repaired.run_id END,
      'run_id_oversized', coalesce(octet_length(repaired.run_id) > 128, false),
      'clock_epoch', CASE WHEN octet_length(repaired.clock_epoch) <= 128 THEN repaired.clock_epoch END,
      'clock_epoch_oversized', coalesce(octet_length(repaired.clock_epoch) > 128, false),
      'codec', CASE WHEN b.descriptor #>> '{format,codec}' LIKE 'avc1.%' THEN 'h264' ELSE 'other' END,
      'timeline_start_us', repaired.timeline_start_us, 'timeline_end_us', repaired.timeline_end_us,
      'time_basis', repaired.time_basis, 'time_uncertainty_us', repaired.time_uncertainty_us,
      'contiguous_with_previous', repaired.contiguous_with_previous,
      'fragment_count', repaired.fragment_count, 'media_bytes', repaired.media_bytes,
      'init_sha256', repaired.init_sha256, 'descriptor_sha256', repaired.descriptor_sha256,
      'occurred_at', to_char(repaired.sealed_at, 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
    ) AS event
    FROM repaired
    JOIN platform.camera_recording_blocks b ON b.id = repaired.recording_block_id
    LEFT JOIN platform.camera_sources c ON c.id = repaired.camera_source_id
    LEFT JOIN platform.camera_stream_profiles s ON s.id = repaired.stream_profile_id
    LEFT JOIN platform.camera_recording_policies p ON p.id = repaired.policy_id
    WHERE repaired.sealed_at IS NOT NULL
      AND EXISTS (SELECT 1 FROM platform.camera_recording_event_settings WHERE enabled)
  ),
  queued AS (
    INSERT INTO platform.camera_recording_event_outbox(payload)
    SELECT CASE
             WHEN octet_length(event::text) > 3700
               THEN event || jsonb_build_object('camera_name', '', 'stream_name', '')
             ELSE event
           END || jsonb_build_object('event_type', 'block.cataloged')
    FROM events
    ORDER BY sealed_at, id
    RETURNING 1
  )
  SELECT (SELECT count(*) FROM repaired), (SELECT count(*) FROM queued)
  """

  def up, do: repair(repo(), @batch_size)

  def down, do: :ok

  @doc false
  def repair(repo, batch_size) do
    %{rows: [[repaired, _queued]]} = repo.query!(@repair_batch, [batch_size], timeout: :infinity)

    if repaired == batch_size, do: repair(repo, batch_size), else: :ok
  end
end
