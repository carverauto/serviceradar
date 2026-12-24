defmodule ServiceRadarWebNGWeb.Settings.MapTilesFormTest do
  @moduledoc "How the tile source form shows what is saved, and what the settings refuse."

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Integrations.MapboxSettings
  alias ServiceRadarWebNGWeb.Settings.IntegrationsLive.MapTiles

  @moduletag :db_free

  @light "https://tiles.example.com/light/{z}/{x}/{y}.png"

  test "shows the saved source without errors" do
    page = saved() |> MapTiles.form(actor()) |> page()

    assert value(page, "tile_url_light") == [@light]
    assert value(page, "tile_url_dark") == []
    assert value(page, "tile_attribution") == ["Example Maps"]
    assert errors(page) == []
  end

  test "a refused source keeps what was typed and says at each field what is wrong" do
    typed = %{
      "tile_url_light" => "https://{s}.example.com/{z}/{x}/{y}.png",
      "tile_url_dark" => "http://tiles.example.com/{z}/{x}/{y}.png",
      "tile_attribution" => ""
    }

    assert {:error, form} = MapTiles.save(saved(), typed, actor())
    page = page(form)

    assert value(page, "tile_url_light") == [typed["tile_url_light"]]
    assert value(page, "tile_url_dark") == [typed["tile_url_dark"]]
    assert [light, dark, attribution] = errors(page)
    assert light =~ "{s} is not supported"
    assert dark =~ "must start with https://"
    assert attribution =~ "is required"
  end

  defp page(form), do: (&MapTiles.panel/1) |> render_component(form: form) |> LazyHTML.from_fragment()

  defp value(page, field), do: page |> LazyHTML.query("input[name='map_tiles[#{field}]']") |> LazyHTML.attribute("value")

  # In the order of the fields on the page.
  defp errors(page), do: page |> LazyHTML.query("label + p") |> Enum.map(&LazyHTML.text/1)

  defp actor, do: SystemActor.system(:map_tiles_form_test)

  defp saved do
    Ecto.put_meta(
      %MapboxSettings{
        id: "00000000-0000-4000-8000-000000000001",
        enabled: false,
        tile_url_light: @light,
        tile_attribution: "Example Maps"
      },
      state: :loaded
    )
  end
end
