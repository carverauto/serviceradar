defmodule ServiceRadarWebNGWeb.DashboardPackageLive.ShowMapboxPayloadTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Integrations.MapboxSettings
  alias ServiceRadarWebNGWeb.DashboardPackageLive.Show

  @moduletag :db_free

  test "includes tile_url_light, tile_url_dark, and tile_attribution when configured" do
    settings = %MapboxSettings{
      enabled: false,
      access_token: "",
      style_light: "mapbox://styles/mapbox/light-v11",
      style_dark: "mapbox://styles/mapbox/dark-v11",
      tile_url_light: "https://tiles.example.com/light/{z}/{x}/{y}.png",
      tile_url_dark: "https://tiles.example.com/dark/{z}/{x}/{y}.png",
      tile_attribution: "Example Maps"
    }

    assert Show.mapbox_payload(settings) == %{
             "enabled" => false,
             "access_token" => "",
             "style_light" => "mapbox://styles/mapbox/light-v11",
             "style_dark" => "mapbox://styles/mapbox/dark-v11",
             "tile_url_light" => "https://tiles.example.com/light/{z}/{x}/{y}.png",
             "tile_url_dark" => "https://tiles.example.com/dark/{z}/{x}/{y}.png",
             "tile_attribution" => "Example Maps"
           }
  end

  test "defaults tile_url_dark to tile_url_light when dark URL is blank or nil" do
    light = "https://tiles.example.com/light/{z}/{x}/{y}.png"

    settings = %MapboxSettings{
      enabled: false,
      tile_url_light: light,
      tile_url_dark: "   ",
      tile_attribution: "Example Maps"
    }

    assert %{
             "tile_url_light" => ^light,
             "tile_url_dark" => ^light,
             "tile_attribution" => "Example Maps"
           } = Show.mapbox_payload(settings)
  end

  test "omits tile URLs and attribution when tile_url_light is absent or settings are nil" do
    without_light = %MapboxSettings{
      enabled: false,
      tile_url_light: nil,
      tile_url_dark: "https://tiles.example.com/dark/{z}/{x}/{y}.png",
      tile_attribution: "Example Maps"
    }

    for input <- [without_light, nil] do
      assert %{
               "tile_url_light" => nil,
               "tile_url_dark" => nil,
               "tile_attribution" => nil
             } = Show.mapbox_payload(input)
    end
  end
end
