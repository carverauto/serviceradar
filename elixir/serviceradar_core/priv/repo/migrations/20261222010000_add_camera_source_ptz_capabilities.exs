defmodule ServiceRadar.Repo.Migrations.AddCameraSourcePtzCapabilities do
  @moduledoc """
  What a camera can be told to do (OpenSpec `add-camera-ptz-control`, design D1).

  Null means the camera is not PTZ, or that no plugin has reported on it yet.
  """

  use Ecto.Migration

  def change do
    alter table(:camera_sources, prefix: "platform") do
      add(:ptz_capabilities, :map)
    end
  end
end
