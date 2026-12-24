defmodule ServiceRadarWebNG.Dashboards.MapTileSource do
  @moduledoc "The settings that hold the raster tile source of maps in the mobile apps."

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Integrations.MapboxSettings

  require Logger

  @doc """
  The saved settings, or nil. A failed read is nil too, and logged: the apps then
  draw their outline map, which is better than no dashboard.

  Reads as the system because not every role that opens a dashboard may read the
  settings. Callers give the viewer only the tile source.
  """
  @spec read() :: MapboxSettings.t() | nil
  def read do
    case MapboxSettings.get_settings(actor: SystemActor.system(:mobile_dashboard), not_found_error?: false) do
      {:ok, settings} -> settings
      {:error, error} -> unreadable(error)
    end
  rescue
    error -> unreadable(error)
  end

  defp unreadable(error) do
    Logger.warning("Map tile source could not be read: #{Exception.message(error)}")
    nil
  end
end
