defmodule ServiceRadar.Repo.Migrations.CreateCameraSnapshots do
  @moduledoc """
  The per-camera still image cache (OpenSpec `add-camera-walls-and-dashboard-catalog`,
  design D6). One row per camera holds the newest edge snapshot and the claim that
  limits how often one is requested, so every web-ng replica shares both.
  """

  use Ecto.Migration

  @prefix "platform"

  def change do
    create table(:camera_snapshots, primary_key: false, prefix: @prefix) do
      add(
        :camera_source_id,
        references(:camera_sources,
          column: :id,
          name: "camera_snapshots_camera_source_id_fkey",
          type: :uuid,
          prefix: @prefix,
          on_delete: :delete_all
        ),
        null: false,
        primary_key: true
      )

      add(:image, :binary)
      add(:captured_at, :utc_datetime_usec)
      add(:request_id, :uuid, null: false)
      add(:requested_at, :utc_datetime_usec, null: false)
      add(:next_request_at, :utc_datetime_usec, null: false)
      add(:failure_class, :text)
    end

    create(
      constraint(:camera_snapshots, :camera_snapshots_image_valid,
        check: """
        (image IS NULL) = (captured_at IS NULL) AND
          (image IS NULL OR octet_length(image) <= 262144)
        """,
        prefix: @prefix
      )
    )
  end
end
