defmodule ServiceRadarWebNG.Dashboards.MapTileSourceTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias ServiceRadarWebNG.Dashboards.MapTileSource

  @moduletag :db_free

  # This tier has no database, so the read fails like it does while one is down.
  test "settings that cannot be read are logged and count as no source" do
    log = capture_log(fn -> assert MapTileSource.read() == nil end)
    assert log =~ "Map tile source could not be read"
  end
end
