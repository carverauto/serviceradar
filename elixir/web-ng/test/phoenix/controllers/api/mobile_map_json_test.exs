defmodule ServiceRadarWebNGWeb.Api.MobileMapJSONTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNGWeb.Api.MobileMapJSON

  @moduletag :db_free

  # contracts/mobile/panel_map.json shows the defaults of the other forms of a layer.
  test "a layer that states nothing gets every default, and what it states is kept" do
    layer = %{"id" => "sites", "type" => "scatterplot", "frame" => "sites", "position" => ["lng", "lat"]}
    sent = Map.delete(layer, "frame")

    assert MobileMapJSON.data(%{"layers" => [layer]}) == %{
             kind: "map",
             fit: true,
             view: nil,
             layers: [Map.merge(sent, %{"radius" => 5, "fill_color" => "brand"})]
           }

    stated = %{"radius" => 9, "fill_color" => "muted", "cluster" => %{"disable_at_zoom" => 3, "fill_color" => "ok"}}
    data = MobileMapJSON.data(%{"fit" => false, "layers" => [Map.merge(layer, stated)]})

    cluster = %{"radius_pixels" => 50, "disable_at_zoom" => 3, "aggregate_fields" => [], "fill_color" => "ok"}
    assert data.fit == false
    assert data.layers == [sent |> Map.merge(stated) |> Map.put("cluster", cluster)]
  end
end
