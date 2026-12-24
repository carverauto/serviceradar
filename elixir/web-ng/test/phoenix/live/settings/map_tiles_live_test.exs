defmodule ServiceRadarWebNGWeb.Settings.MapTilesLiveTest do
  use ServiceRadarWebNGWeb.ConnCase, async: true
  use ServiceRadarWebNG.AshTestHelpers

  import Phoenix.LiveViewTest

  alias ServiceRadar.Identity.User
  alias ServiceRadar.Integrations.MapboxSettings
  alias ServiceRadarWebNG.AccountsFixtures

  @moduletag :web_ng_shared_fixture_db

  @light "https://tiles.example.com/light/{z}/{x}/{y}.png"
  @source %{"tile_url_light" => @light, "tile_url_dark" => "", "tile_attribution" => "Example Maps"}

  setup %{conn: conn} do
    admin = AccountsFixtures.user_fixture(%{role: :admin})
    {:ok, view, _html} = conn |> log_in_user(admin) |> live(~p"/settings/networks/integrations?tab=mapbox")
    %{admin: admin, view: view}
  end

  test "the tile form and the Mapbox form do not clear each other's fields", %{view: view} do
    save_mapbox(view, "mapbox://styles/example/first")
    assert save_tiles(view, @source) =~ "Map tiles saved"
    assert %{style_light: "mapbox://styles/example/first", tile_url_light: @light} = settings()

    save_mapbox(view, "mapbox://styles/example/second")

    assert %{
             style_light: "mapbox://styles/example/second",
             tile_url_light: @light,
             tile_url_dark: nil,
             tile_attribution: "Example Maps"
           } = settings()

    assert has_element?(view, "#map-tiles-form input[value='#{@light}']")
  end

  test "a source that another administrator changed meanwhile is checked as it is now", %{view: view} do
    save_tiles(view, @source)
    empty = %{tile_url_light: nil, tile_attribution: nil}
    {:ok, _} = MapboxSettings.update_settings(settings(), empty, actor: system_actor())

    # The page still shows the light address, so the form sends all three fields.
    save_tiles(view, %{@source | "tile_url_dark" => "https://tiles.example.com/dark/{z}/{x}/{y}.png"})
    assert %{tile_url_light: @light, tile_attribution: "Example Maps"} = settings()
  end

  test "an administrator who became a viewer cannot save any more", %{admin: admin, view: view} do
    # The last administrator cannot be demoted.
    admin_user_fixture()
    before = settings()

    User
    |> Ash.get!(admin.id, actor: system_actor())
    |> Ash.Changeset.for_update(:update_role, %{role: :viewer}, actor: system_actor())
    |> Ash.update!()

    assert save_tiles(view, @source) =~ "Not authorized to manage integrations"
    assert settings().tile_url_light == before.tile_url_light
  end

  # The message comes from the component, after the event was answered.
  defp save_tiles(view, source) do
    view |> form("#map-tiles-form", %{"map_tiles" => source}) |> render_submit()
    render(view)
  end

  defp save_mapbox(view, style) do
    view |> form("form[phx-submit='mapbox_save']", %{"mapbox" => %{"style_light" => style}}) |> render_submit()
  end

  defp settings do
    {:ok, settings} = MapboxSettings.get_settings(actor: system_actor())
    settings
  end
end
