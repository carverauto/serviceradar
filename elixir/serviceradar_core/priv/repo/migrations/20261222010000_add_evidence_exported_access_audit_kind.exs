defmodule ServiceRadar.Repo.Migrations.AddEvidenceExportedAccessAuditKind do
  @moduledoc """
  Allows `evidence_exported` rows in `platform.camera_recording_access_audits`
  so capability-gated evidence bundle exports are audited before RPC dispatch.
  """

  use Ecto.Migration

  def up do
    drop_if_exists(
      constraint(:camera_recording_access_audits, :camera_recording_access_audits_valid,
        prefix: "platform"
      )
    )

    create(
      constraint(:camera_recording_access_audits, :camera_recording_access_audits_valid,
        check: """
        window_end_us > window_start_us AND
        event_kind IN ('playlist_window', 'hold_placed', 'hold_released', 'semantic_search', 'evidence_exported') AND
        (event_kind = 'semantic_search' OR camera_source_id IS NOT NULL) AND
        btrim(actor_id) <> '' AND octet_length(actor_id) <= 255 AND
        (source_mode IS NULL OR source_mode IN ('auto', 'local', 'archive')) AND
        (time_basis IS NULL OR time_basis IN ('received', 'camera_reported')) AND
        (segment_count IS NULL OR segment_count >= 0)
        """,
        prefix: "platform"
      )
    )
  end

  def down do
    drop_if_exists(
      constraint(:camera_recording_access_audits, :camera_recording_access_audits_valid,
        prefix: "platform"
      )
    )

    create(
      constraint(:camera_recording_access_audits, :camera_recording_access_audits_valid,
        check: """
        window_end_us > window_start_us AND
        event_kind IN ('playlist_window', 'hold_placed', 'hold_released', 'semantic_search') AND
        (event_kind = 'semantic_search' OR camera_source_id IS NOT NULL) AND
        btrim(actor_id) <> '' AND octet_length(actor_id) <= 255 AND
        (source_mode IS NULL OR source_mode IN ('auto', 'local', 'archive')) AND
        (time_basis IS NULL OR time_basis IN ('received', 'camera_reported')) AND
        (segment_count IS NULL OR segment_count >= 0)
        """,
        prefix: "platform"
      )
    )
  end
end
