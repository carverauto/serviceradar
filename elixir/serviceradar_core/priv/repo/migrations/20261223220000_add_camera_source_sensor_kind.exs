defmodule ServiceRadar.Repo.Migrations.AddCameraSourceSensorKind do
  @moduledoc """
  Whether a camera source is a camera or a radar (OpenSpec
  `add-axis-radar-support`, design D2).

  Null means that no plugin has reported a kind, and reads as a camera.
  """

  use Ecto.Migration

  def change do
    alter table(:camera_sources, prefix: "platform") do
      add(:sensor_kind, :text)
    end
  end
end
