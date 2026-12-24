defmodule ServiceRadar.Repo.Migrations.AddMapTileSourceToMapboxSettings do
  @moduledoc """
  Adds the raster tile source that maps in the mobile apps use.

  The `mapbox_settings` table is a singleton managed manually (the resource sets
  `migrate? false`), so the columns are added by hand here.
  """

  use Ecto.Migration

  def change do
    alter table(:mapbox_settings, prefix: "platform") do
      add(:tile_url_light, :text)
      add(:tile_url_dark, :text)
      add(:tile_attribution, :text)
    end
  end
end
