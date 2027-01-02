defmodule ServiceRadarWebNGWeb.ObservabilityComponentsTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNGWeb.ObservabilityComponents

  @moduletag :db_free

  test "observability_chrome flattens its wrapper so sticky observability_tabs spans the page" do
    doc =
      (&ObservabilityComponents.observability_chrome/1)
      |> render_component(active_pane: "netflows")
      |> LazyHTML.from_fragment()

    wrapper = LazyHTML.query(doc, "div.contents")
    assert Enum.count(wrapper) == 1

    nav = LazyHTML.query(doc, "nav#observability-tabs")
    assert Enum.count(nav) == 1
    assert LazyHTML.attribute(nav, "aria-label") == ["Observability views"]

    classes = nav |> LazyHTML.attribute("class") |> List.first() |> String.split()

    for expected <- [
          "sticky",
          "top-[calc(var(--sr-ops-topbar-offset,var(--sr-ops-topbar-height,4rem))+0.5rem)]",
          "z-20",
          "bg-sr-surface/95",
          "backdrop-blur-md",
          "shadow-xs"
        ] do
      assert expected in classes
    end
  end
end
