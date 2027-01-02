defmodule ServiceRadarWebNGWeb.DeviceLive.DeviceTabsComponentsTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNGWeb.DeviceLive.DeviceTabsComponents

  @moduletag :db_free

  test "renders grouped top-level categories with no sub-bar on overview" do
    html =
      render_component(&DeviceTabsComponents.device_tabs/1,
        device_row: %{"uid" => "sr:router-1"},
        active_tab: "details",
        has_hardware_health: true,
        can_view_l2: true,
        can_view_routing: true
      )

    assert html =~ ~s(id="device-tab-category-overview")
    assert html =~ ~s(id="device-tab-category-system")
    assert html =~ ~s(id="device-tab-category-network")
    assert html =~ ~s(id="device-tab-category-observability")
    refute html =~ ~s(id="device-sub-tabs")
  end

  test "hides empty System category when no system sub-tabs are visible" do
    html =
      render_component(&DeviceTabsComponents.device_tabs/1,
        device_row: %{"uid" => "sr:router-1"},
        active_tab: "details",
        can_view_l2: true
      )

    refute html =~ ~s(id="device-tab-category-system")
    assert html =~ ~s(id="device-tab-category-network")
    assert html =~ ~s(id="device-tab-category-observability")
  end

  test "Network category targets first enabled sub-tab while Interfaces is loading" do
    html =
      render_component(&DeviceTabsComponents.device_tabs/1,
        device_row: %{"uid" => "sr:router-1"},
        active_tab: "details",
        details_loading: true,
        can_view_l2: true,
        can_view_routing: true
      )

    assert html =~ ~s(id="device-tab-category-network")
    assert html =~ ~s(phx-value-tab="l2")
  end

  test "System category navigates directly when Power is its only visible item" do
    html =
      render_component(&DeviceTabsComponents.device_tabs/1,
        device_row: %{"uid" => "sr:router-1"},
        active_tab: "details",
        power_tab_visible: true
      )

    assert html =~ ~s(id="device-tab-category-system")
    assert html =~ ~s(href="/devices/sr%3Arouter-1/power")
  end

  test "deep-link active_tab shows owning category sub-bar and marks sub-tab active" do
    html =
      render_component(&DeviceTabsComponents.device_tabs/1,
        device_row: %{"uid" => "sr:router-1"},
        active_tab: "routing",
        can_view_l2: true,
        can_view_routing: true
      )

    assert html =~ ~s(id="device-sub-tabs")
    assert html =~ ~s(id="device-tab-l2")
    assert html =~ ~s(id="device-tab-routing")
    assert html =~ ~s(aria-selected="true")
  end

  test "keeps interface and flow navigation visible while availability is being checked" do
    html =
      render_component(&DeviceTabsComponents.device_tabs/1,
        device_row: %{"uid" => "sr:router-1"},
        active_tab: "l2",
        can_view_l2: true,
        details_loading: true,
        interface_availability: :checking,
        flow_availability: :checking
      )

    assert html =~ "Interfaces"
    assert html =~ "Flows"
    assert html =~ "Checking interface availability"
    assert html =~ "Checking flows availability"
    assert html =~ "disabled"
  end

  test "an inconclusive probe remains retryable after the details batch completes" do
    html =
      render_component(&DeviceTabsComponents.device_tabs/1,
        device_row: %{"uid" => "sr:router-1"},
        active_tab: "interfaces",
        has_ifaces: true,
        has_flows: true,
        interface_availability: :unknown,
        flow_availability: :unknown
      )

    assert html =~ "Interface availability was inconclusive; open to retry"
    assert html =~ "Flows availability was inconclusive; open to retry"
    refute html =~ "disabled"
  end

  test "hides interface and flow tabs when the probe did not confirm data" do
    html =
      render_component(&DeviceTabsComponents.device_tabs/1,
        device_row: %{"uid" => "sr:router-1"},
        active_tab: "l2",
        can_view_l2: true,
        details_loading: false,
        has_ifaces: false,
        has_flows: false,
        interface_availability: :unknown,
        flow_availability: :unknown
      )

    refute html =~ "Interfaces"
    refute html =~ "Flows"
  end
end
