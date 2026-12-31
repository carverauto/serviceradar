defmodule ServiceRadarWebNGWeb.DeviceLive.PassiveVisibilityFiltersTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNGWeb.DeviceLive.IndexView.Filters

  @moduletag :db_free

  test "renders all required passive visibility quick-filter chips" do
    html =
      render_component(&Filters.render/1,
        srql: %{query: "in:devices"},
        composite_checks: []
      )

    assert html =~ "devices-passive-quick-filters"
    assert html =~ "Passive-only"
    assert html =~ "Passive Classified"
    assert html =~ "Unclassified"
    assert html =~ "Has JA4"
    assert html =~ "Has HASSH"
    assert html =~ "OT / ICS Protocols"
  end

  test "toggle_filter_query composes and removes predicates cleanly" do
    srql = %{query: "in:devices availability:available"}

    added = Filters.toggle_filter_query(srql, "unclassified:true")
    assert added == "in:devices availability:available unclassified:true"

    removed = Filters.toggle_filter_query(%{query: added}, "unclassified:true")
    assert removed == "in:devices availability:available"

    assert Filters.predicate_active?(%{query: added}, "unclassified:true")
    refute Filters.predicate_active?(%{query: removed}, "unclassified:true")
  end

  test "toggle_filter_query prepends in:devices when query is empty" do
    assert Filters.toggle_filter_query(%{query: ""}, "ja4:%") == "in:devices ja4:%"

    assert Filters.toggle_filter_query(%{query: ""}, "dpi_protocol:(modbus_tcp,bacnet_ip)") ==
             "in:devices dpi_protocol:(modbus_tcp,bacnet_ip)"
  end
end
