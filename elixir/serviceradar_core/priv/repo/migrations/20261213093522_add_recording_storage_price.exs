defmodule ServiceRadar.Repo.Migrations.AddRecordingStoragePrice do
  @moduledoc false
  use Ecto.Migration

  def up do
    alter table(:camera_recording_archive_settings, prefix: "platform") do
      add(:object_price_per_gib_month, :decimal)
    end

    create(
      constraint(:camera_recording_archive_settings, :camera_archive_settings_object_price,
        check: "object_price_per_gib_month BETWEEN 0 AND 1000",
        prefix: "platform"
      )
    )
  end

  def down do
    drop_if_exists(
      constraint(:camera_recording_archive_settings, :camera_archive_settings_object_price,
        prefix: "platform"
      )
    )

    alter table(:camera_recording_archive_settings, prefix: "platform") do
      remove(:object_price_per_gib_month)
    end
  end
end
