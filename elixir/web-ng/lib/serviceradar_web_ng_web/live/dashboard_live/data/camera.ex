defmodule ServiceRadarWebNGWeb.DashboardLive.Data.Camera do
  @moduledoc false

  defmacro __using__(_opts) do
    quote do
      # Scoped aggregates over the caller's whole authorized camera population;
      # retired cameras are left out (`ServiceRadarWebNG.CameraFleetSummary`).
      defp camera_summary(scope), do: ServiceRadarWebNG.CameraFleetSummary.summarize(scope)
    end
  end
end
