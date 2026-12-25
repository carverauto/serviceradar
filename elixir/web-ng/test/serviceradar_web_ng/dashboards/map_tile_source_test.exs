defmodule ServiceRadarWebNG.Dashboards.MapTileSourceTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias ServiceRadar.Integrations.MapboxSettings
  alias ServiceRadarWebNG.Dashboards.MapTileSource

  @moduletag :db_free

  # This tier has no database, so the read fails like it does while one is down.
  test "settings that cannot be read are logged and count as no source" do
    log = capture_log(fn -> assert MapTileSource.read() == nil end)
    assert log =~ "Map tile source could not be read"
  end

  test "origins extracts unique validated https origins from light and dark tile URLs" do
    settings = %MapboxSettings{
      tile_url_light: "https://tiles.example.com/light/{z}/{x}/{y}.png",
      tile_url_dark: "https://dark-tiles.example.com:8443/dark/{z}/{x}/{y}.png"
    }

    assert MapTileSource.origins(settings) == [
             "https://dark-tiles.example.com:8443",
             "https://tiles.example.com"
           ]

    same_host = %{settings | tile_url_dark: "https://tiles.example.com/dark/{z}/{x}/{y}.png"}
    assert MapTileSource.origins(same_host) == ["https://tiles.example.com"]

    ipv6 = %MapboxSettings{tile_url_light: "https://[2001:db8::1]:8443/{z}/{x}/{y}.png"}
    assert MapTileSource.origins(ipv6) == ["https://[2001:db8::1]:8443"]

    assert MapTileSource.origins(%MapboxSettings{tile_url_light: nil, tile_url_dark: settings.tile_url_dark}) == []
    assert MapTileSource.origins(%MapboxSettings{tile_url_light: "   "}) == []
    assert MapTileSource.origins(nil) == []
  end

  test "origins rejects non-https, userinfo, and placeholder-in-host URLs" do
    settings = %MapboxSettings{
      tile_url_light: "http://tiles.example.com/{z}/{x}/{y}.png",
      tile_url_dark: "https://user:pass@tiles.example.com/{z}/{x}/{y}.png"
    }

    assert MapTileSource.origins(settings) == []

    wildcard = %MapboxSettings{tile_url_light: "https://{s}.example.com/{z}/{x}/{y}.png"}
    assert MapTileSource.origins(wildcard) == []

    for url <- ["https://{z}.example.com/{x}/{y}.png", "https://tiles.example.com:844{z}/{x}/{y}.png"] do
      assert MapTileSource.origins(%MapboxSettings{tile_url_light: url}) == []
    end

    invalid_light = %MapboxSettings{
      tile_url_light: "http://tiles.example.com/{z}/{x}/{y}.png",
      tile_url_dark: "https://dark.example.com/{z}/{x}/{y}.png"
    }

    assert MapTileSource.origins(invalid_light) == []
  end
end
