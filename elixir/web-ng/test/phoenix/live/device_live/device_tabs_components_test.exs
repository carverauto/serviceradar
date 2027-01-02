defmodule ServiceRadarWebNGWeb.DeviceLive.DeviceTabsComponentsTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias ServiceRadarWebNGWeb.DeviceLive.DeviceTabsComponents

  @moduletag :db_free

  test "renders standalone Overview with grouped Network, System, and Observability rail sections" do
    html =
      render_component(&DeviceTabsComponents.device_tabs/1,
        device_row: %{"uid" => "sr:router-1"},
        active_tab: "details",
        has_hardware_health: true,
        can_view_l2: true,
        can_view_routing: true,
        configs_tab_visible: true
      )

    doc = LazyHTML.from_fragment(html)

    assert Enum.count(LazyHTML.query(doc, "#device-tabs-nav")) == 1
    assert Enum.count(LazyHTML.query(doc, "#device-tab-details[aria-current='true']")) == 1
    refute html =~ ~s(id="device-nav-group-overview")
    refute html =~ ~s(id="device-sub-tabs")
    refute html =~ ~s(id="device-tab-category-)

    assert Enum.count(LazyHTML.query(doc, "#device-nav-group-network")) == 1
    assert Enum.count(LazyHTML.query(doc, "#device-nav-group-system")) == 1
    assert Enum.count(LazyHTML.query(doc, "#device-nav-group-observability")) == 1

    # All visible section links/buttons are reachable in one click.
    assert Enum.count(LazyHTML.query(doc, "#device-tab-l2[phx-value-tab='l2']")) == 1
    assert Enum.count(LazyHTML.query(doc, "#device-tab-routing[phx-value-tab='routing']")) == 1
    assert Enum.count(LazyHTML.query(doc, "#device-configs-tab[href='/devices/sr%3Arouter-1/configs']")) == 1
    assert Enum.count(LazyHTML.query(doc, "#device-tab-health[phx-value-tab='health']")) == 1
    assert Enum.count(LazyHTML.query(doc, "#device-tab-events[phx-value-tab='events']")) == 1
    assert Enum.count(LazyHTML.query(doc, "#device-tab-alerts[phx-value-tab='alerts']")) == 1

    # Single DOM tree guarantees unique IDs across mobile drawer toggle and desktop rail.
    ids = LazyHTML.attribute(LazyHTML.query(doc, "[id]"), "id")
    assert Enum.uniq(ids) == ids
  end

  test "omits empty System group when no system items are visible" do
    html =
      render_component(&DeviceTabsComponents.device_tabs/1,
        device_row: %{"uid" => "sr:router-1"},
        active_tab: "details",
        can_view_l2: true
      )

    refute html =~ ~s(id="device-nav-group-system")
    assert html =~ ~s(id="device-nav-group-network")
    assert html =~ ~s(id="device-nav-group-observability")
  end

  test "renders Power navigation link inside System group when visible" do
    html =
      render_component(&DeviceTabsComponents.device_tabs/1,
        device_row: %{"uid" => "sr:router-1"},
        active_tab: "details",
        power_tab_visible: true
      )

    assert html =~ ~s(id="device-nav-group-system")
    assert html =~ ~s(href="/devices/sr%3Arouter-1/power")
  end

  test "marks active section with aria-current and mirrors it in the mobile toggle label" do
    html =
      render_component(&DeviceTabsComponents.device_tabs/1,
        device_row: %{"uid" => "sr:router-1"},
        active_tab: "routing",
        can_view_l2: true,
        can_view_routing: true
      )

    doc = LazyHTML.from_fragment(html)

    assert Enum.count(LazyHTML.query(doc, "#device-tab-routing[aria-current='true']")) == 1
    assert Enum.empty?(LazyHTML.query(doc, "#device-tab-l2[aria-current='true']"))

    mobile_toggle = LazyHTML.query(doc, "label[for='device-sections-drawer']")
    assert LazyHTML.text(mobile_toggle) =~ "Routing"
  end

  test "renders compact open alerts badge only when count is a positive integer" do
    with_badge =
      render_component(&DeviceTabsComponents.device_tabs/1,
        device_row: %{"uid" => "sr:router-1"},
        active_tab: "details",
        open_alerts_count: 4
      )

    capped_badge =
      render_component(&DeviceTabsComponents.device_tabs/1,
        device_row: %{"uid" => "sr:router-1"},
        active_tab: "alerts",
        open_alerts_count: 142
      )

    zero_badge =
      render_component(&DeviceTabsComponents.device_tabs/1,
        device_row: %{"uid" => "sr:router-1"},
        active_tab: "details",
        open_alerts_count: 0
      )

    nil_badge =
      render_component(&DeviceTabsComponents.device_tabs/1,
        device_row: %{"uid" => "sr:router-1"},
        active_tab: "details",
        open_alerts_count: nil
      )

    assert with_badge =~ ~s(data-tab-badge="alerts")
    assert with_badge =~ "4"
    assert capped_badge =~ "99+"
    refute zero_badge =~ ~s(data-tab-badge="alerts")
    refute nil_badge =~ ~s(data-tab-badge="alerts")
  end

  test "renders count badges for interfaces, guests, process listeners, events, and logs" do
    html =
      render_component(&DeviceTabsComponents.device_tabs/1,
        device_row: %{"uid" => "sr:router-1"},
        active_tab: "details",
        has_ifaces: true,
        interfaces_count: 100,
        has_virtualization_guests: true,
        guests_count: 3,
        process_listeners_tab_visible: true,
        process_listeners_count: 7,
        events_count: "50+",
        has_logs: true,
        logs_count: "50+"
      )

    doc = LazyHTML.from_fragment(html)

    assert doc |> LazyHTML.query("[data-tab-badge='interfaces']") |> LazyHTML.text() |> String.trim() == "99+"
    assert doc |> LazyHTML.query("[data-tab-badge='guests']") |> LazyHTML.text() |> String.trim() == "3"
    assert doc |> LazyHTML.query("[data-tab-badge='process-listeners']") |> LazyHTML.text() |> String.trim() == "7"
    assert doc |> LazyHTML.query("[data-tab-badge='events']") |> LazyHTML.text() |> String.trim() == "50+"
    assert doc |> LazyHTML.query("[data-tab-badge='logs']") |> LazyHTML.text() |> String.trim() == "50+"

    hidden_html =
      render_component(&DeviceTabsComponents.device_tabs/1,
        device_row: %{"uid" => "sr:router-1"},
        active_tab: "details",
        has_ifaces: true,
        interfaces_count: 0,
        has_virtualization_guests: true,
        guests_count: nil,
        process_listeners_tab_visible: true,
        process_listeners_count: "0",
        events_count: "",
        has_logs: true,
        logs_count: nil
      )

    refute hidden_html =~ "data-tab-badge="
  end

  test "does not show interface and flow navigation speculatively while details load on another tab" do
    for active_tab <- ["details", "l2"] do
      html =
        render_component(&DeviceTabsComponents.device_tabs/1,
          device_row: %{"uid" => "sr:router-1"},
          active_tab: active_tab,
          can_view_l2: true,
          details_loading: true,
          interface_availability: :checking,
          flow_availability: :checking
        )

      refute html =~ "Interfaces"
      refute html =~ "Flows"
    end
  end

  test "keeps deep-linked interface and flow navigation visible while availability is being checked" do
    interfaces_html =
      render_component(&DeviceTabsComponents.device_tabs/1,
        device_row: %{"uid" => "sr:router-1"},
        active_tab: "interfaces",
        details_loading: true,
        interface_availability: :checking,
        flow_availability: :checking
      )

    assert interfaces_html =~ "Interfaces"
    assert interfaces_html =~ "Checking interface availability"
    assert interfaces_html =~ "disabled"
    refute interfaces_html =~ "Flows"

    flows_html =
      render_component(&DeviceTabsComponents.device_tabs/1,
        device_row: %{"uid" => "sr:router-1"},
        active_tab: "flows",
        details_loading: true,
        interface_availability: :checking,
        flow_availability: :checking
      )

    assert flows_html =~ "Flows"
    assert flows_html =~ "Checking flows availability"
    assert flows_html =~ "disabled"
    refute flows_html =~ "Interfaces"
  end

  test "pins the desktop left rail below the sticky ops topbar offset" do
    html =
      render_component(&DeviceTabsComponents.device_tabs/1,
        device_row: %{"uid" => "sr:router-1"},
        active_tab: "details"
      )

    assert html =~ "lg:sticky"
    assert html =~ "--sr-ops-topbar-offset"
    assert html =~ "--sr-ops-topbar-height"
    assert html =~ "lg:max-h-"
    assert html =~ "lg:overflow-y-auto"
    assert html =~ "lg:overscroll-contain"
    refute html =~ "lg:top-4"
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
