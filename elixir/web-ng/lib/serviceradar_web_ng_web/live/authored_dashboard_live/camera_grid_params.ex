defmodule ServiceRadarWebNGWeb.AuthoredDashboardLive.CameraGridParams do
  @moduledoc """
  The panel editor's form fields for a camera grid, and the `visual_config` they
  stand for. A number that does not parse is passed on as typed, so saving
  reports it instead of quietly using a default.
  """

  alias ServiceRadar.Dashboards.CameraGrid

  def default, do: from_config(%{})

  def from_config(config) do
    settings = CameraGrid.settings(config)

    %{
      "camera_page_size" => to_string(settings.page_size),
      "camera_pins" => Enum.join(settings.pinned_camera_ids, ","),
      "camera_tour_seconds" => to_string(settings.tour_interval_seconds),
      "camera_show_offline" => to_string(settings.show_offline)
    }
  end

  def config(params) do
    config = %{
      "page_size" => number(params["camera_page_size"]),
      "pinned_camera_ids" => pins(params["camera_pins"]),
      "show_offline" => params["camera_show_offline"] != "false"
    }

    case number(params["camera_tour_seconds"]) do
      nil -> config
      seconds -> Map.put(config, "tour_interval_seconds", seconds)
    end
  end

  @doc "The camera ids in the pins field, in order."
  def pins(value), do: value |> to_string() |> String.split(~r/[\s,]+/, trim: true)

  defp number(value) do
    value = value |> to_string() |> String.trim()

    case Integer.parse(value) do
      {number, ""} -> number
      _other -> if value == "", do: nil, else: value
    end
  end
end
