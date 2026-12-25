defmodule ServiceRadarWebNGWeb.DashboardLive.DashboardLayoutTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias Phoenix.LiveView.Lifecycle
  alias Phoenix.LiveView.Socket
  alias ServiceRadarWebNGWeb.DashboardLive.Data
  alias ServiceRadarWebNGWeb.DashboardLive.Index.Common
  alias ServiceRadarWebNGWeb.DashboardLive.Index.MapPanel
  alias ServiceRadarWebNGWeb.DashboardLive.Index.ObservabilityPanel
  alias ServiceRadarWebNGWeb.DashboardLive.Index.VirtualizationPanel
  alias ServiceRadarWebNGWeb.LogLive.Index, as: LogLiveIndex
  alias ServiceRadarWebNGWeb.Router

  @moduletag :db_free

  test "combines events over time above observability metrics in one side card" do
    html =
      render_component(&ObservabilityPanel.render/1,
        dashboard: %{
          observability_metrics: [],
          security_trend: [],
          security_trend_max: 0,
          events_window: "last_24h"
        }
      )

    events_at = :binary.match(html, "Events Over Time")
    metrics_at = :binary.match(html, "Metrics")

    assert html =~ "Events Over Time"
    assert html =~ "dashboard-events-window"
    assert html =~ "Last 24 hours"
    assert html =~ "sr-ops-observability-split"
    assert html =~ "sr-ops-observability-panel"
    refute html =~ ">Observability</h2>"
    refute html =~ "sr-ops-span-full"
    refute html =~ "lg:col-span-12"
    assert html =~ "No event trend data"
    refute html =~ "Observability Metrics"
    assert events_at < metrics_at
  end

  test "NetFlow map exposes the dashboard window select and Full Screen window param" do
    html =
      render_component(&MapPanel.render/1,
        dashboard:
          Data.empty()
          |> Map.put(:dashboard_package_instances, [])
          |> Map.put(:map_view, "netflow")
          |> Map.put(:netflow_window, "last_6h")
      )

    assert html =~ "dashboard-netflow-window"
    assert html =~ "Last 6 hours"
    assert html =~ "netflow-map?window=last_6h"
  end

  test "map query failures are not reported as unconfigured collectors" do
    sources =
      Data.empty()
      |> Map.put(:loaded, %{netflow: true})
      |> Map.put(:window_errors, %{"netflow" => "Unable to load this window."})
      |> Map.put(:dashboard_package_instances, [])

    dashboard = Map.merge(sources, Data.derive(sources))
    assert dashboard.module_states.netflow == :error
    assert dashboard.map_empty_title == "Unable to load NetFlow map"
    html = render_component(&MapPanel.render/1, dashboard: dashboard)
    assert html =~ "Unable to load NetFlow map"
    assert html =~ "Select a time window to retry"
    refute html =~ "collector not configured"
    refute html =~ "Configure a NetFlow"
  end

  test "empty KPI cards start loading independently of NetFlow" do
    empty = Data.empty()
    assets = Enum.find(empty.kpi_cards, &(&1.title == "Total Assets"))

    derived =
      Data.derive(
        Map.merge(empty, %{
          device_summary: %{total: 42, available: 40, unavailable: 2},
          kpi_loading: %{assets: false},
          loaded: %{inventory: true}
        })
      )

    ready = Enum.find(derived.kpi_cards, &(&1.title == "Total Assets"))

    assert assets.loading
    assert empty.module_states.netflow == :loading
    refute ready.loading
    assert ready.value == "42"
    assert derived.module_states.inventory == :active
    assert derived.module_states.netflow == :loading
  end

  test "Network Health KPI card links to /observability/netflows while Service Health links to /services" do
    sources =
      Map.merge(Data.empty(), %{
        device_summary: %{total: 42, available: 40, unavailable: 2, unknown: 0},
        services_summary: %{
          total: 12,
          available: 12,
          unavailable: 0,
          availability_pct: 100.0,
          last_updated: nil,
          check_count: 12
        },
        flow_summary: %{bytes_total: 1_048_576, packets_total: 4_096, flow_count: 128, bps: 125_000.0, pps: 64.0},
        kpi_loading: %{assets: false, threat: false, network_health: false, alerts: false, events: false},
        loaded: %{inventory: true, health: true, netflow: true, security_events: true, siem: true}
      })

    dashboard = Map.merge(sources, Data.derive(sources))
    visible_cards = Common.visible_kpi_cards(dashboard.kpi_cards, dashboard.camera_summary, dashboard.survey_summary)

    kpi_html =
      Enum.map_join(visible_cards, "\n", fn card ->
        render_component(&Common.kpi_card/1, card: card)
      end)

    kpi_doc = LazyHTML.from_fragment(kpi_html)

    network_health_links =
      LazyHTML.query(
        kpi_doc,
        "a.sr-ops-kpi-card[href='/observability/netflows'][aria-label='Open NetFlow analytics']"
      )

    assert length(Enum.to_list(network_health_links)) == 1
    assert LazyHTML.text(network_health_links) =~ "Network Health"
    assert Enum.empty?(LazyHTML.query(kpi_doc, "a.sr-ops-kpi-card[href='/services']"))
    assert Enum.empty?(LazyHTML.query(kpi_doc, "a.sr-ops-kpi-card[aria-label='Open service health']"))

    obs_html = render_component(&ObservabilityPanel.render/1, dashboard: dashboard)
    obs_doc = LazyHTML.from_fragment(obs_html)

    service_health_links =
      LazyHTML.query(
        obs_doc,
        "a.sr-ops-metric-card[href='/services'][aria-label='Open service health metrics']"
      )

    assert length(Enum.to_list(service_health_links)) == 1
    assert LazyHTML.text(service_health_links) =~ "Service Health"

    # Independent route & handler verification: the destination href resolves to LogLive.Index :netflows.
    route_info = Phoenix.Router.route_info(Router, "GET", "/observability/netflows", "localhost")
    assert %{phoenix_live_view: {LogLiveIndex, :netflows, _, _}} = route_info

    socket = %Socket{
      endpoint: ServiceRadarWebNGWeb.Endpoint,
      router: Router,
      view: LogLiveIndex,
      assigns: %{__changed__: %{}, flash: %{}, live_action: :netflows, current_scope: nil},
      private: %{lifecycle: %Lifecycle{}, live_temp: %{}}
    }

    {:ok, mounted} = LogLiveIndex.mount(%{}, %{}, socket)
    {:noreply, resolved} = LogLiveIndex.handle_params(%{}, "http://localhost/observability/netflows", mounted)

    assert resolved.assigns.active_tab == "netflows"
    assert resolved.assigns.srql.entity == "flows"
    assert resolved.assigns.srql.page_path == "/observability/netflows"
  end

  test "keeps virtualization on the three-card row when inventory is empty" do
    html =
      render_component(&VirtualizationPanel.render/1,
        dashboard: %{
          virtualization_summary: %{
            available: false,
            status_label: "No inventory",
            status_tone: "idle"
          }
        }
      )

    assert html =~ "Virtualization Efficiency"
    assert html =~ "No hypervisor inventory"
    refute html =~ "lg:col-span-4"
    refute html =~ "sr-ops-span-full"
    refute html =~ "lg:col-span-12"
  end

  test "optional camera and fieldsurvey cards do not pin a half-row span" do
    camera_src = File.read!(index_path("camera_panel.ex"))
    survey_src = File.read!(index_path("fieldsurvey_panel.ex"))

    refute camera_src =~ "col-span"
    refute survey_src =~ "col-span"
    assert camera_src =~ "Camera Operations"
    assert survey_src =~ "FieldSurvey Heatmap"
  end

  test "dashboard CSS grows leftover flex tracks instead of leaving empty columns" do
    css = File.read!(css_path())

    assert css =~ ".sr-ops-grid-secondary > *"
    assert css =~ "flex: 1 1 0%"
    assert css =~ ".sr-ops-grid-secondary:not(:has(> .sr-ops-panel))"
    assert css =~ ".sr-ops-kpi-grid > *"
    assert css =~ ".sr-ops-grid-trio > *"
    assert css =~ "align-items: stretch"
    refute css =~ ~r/\.sr-ops-grid-secondary[^{]*\{[^}]*grid-template-columns:\s*repeat\(12/
    refute css =~ "lg:col-span-6"
  end

  test "map sits beside events and stretches with the events card" do
    css = File.read!(css_path())

    assert css =~ ".sr-ops-grid-primary > .sr-ops-map-panel > .sr-ops-map-shell"
    assert css =~ "min-height: 14rem"
    refute css =~ "min-height: 26rem"
    refute css =~ "min-height: 11rem"
    refute css =~ "min-height: 22rem"
    assert css =~ ".sr-ops-grid-primary > .sr-ops-map-panel > .sr-ops-map-stats"
    assert css =~ "flex: 0 0 auto"
    assert css =~ ".sr-ops-observability-split .sr-ops-metric-sparkline-wrap"
    assert css =~ "height: 5.4rem"
    assert css =~ ".sr-ops-observability-split .sr-ops-metric-grid"
    assert css =~ "grid-template-columns: repeat(4, minmax(0, 1fr))"
  end

  test "keeps fieldsurvey, camera, and the three-card row out from under the map" do
    src = File.read!(index_path("page.ex"))
    css = File.read!(css_path())

    map_at = :binary.match(src, "MapPanel.render")
    obs_at = :binary.match(src, "ObservabilityPanel.render")
    secondary_at = :binary.match(src, "sr-ops-grid-secondary")
    trio_at = :binary.match(src, "sr-ops-grid-trio")
    stack_at = :binary.match(src, "sr-ops-grid-trio-stack")
    camera_at = :binary.match(src, "CameraPanel.render")
    virt_at = :binary.match(src, "VirtualizationPanel.render")

    assert map_at < obs_at
    assert obs_at < secondary_at
    assert secondary_at < trio_at
    assert trio_at < stack_at
    assert stack_at < virt_at
    assert virt_at < camera_at
    assert camera_at > trio_at
    refute css =~ ".sr-ops-grid-primary > .sr-ops-grid-trio"
    refute css =~ "grid-row: 1 / span 2"
  end

  test "stacks vuln and threat when cameras join the trio row" do
    css = File.read!(css_path())
    camera_src = File.read!(index_path("camera_panel.ex"))

    assert camera_src =~ "sr-ops-camera-panel"
    assert css =~ ".sr-ops-grid-trio > .sr-ops-grid-trio-stack"
    assert css =~ "flex: 2 1 0%"
    assert css =~ ".sr-ops-grid-trio:has(.sr-ops-camera-panel) > .sr-ops-grid-trio-stack"
    assert css =~ "flex-direction: column"
  end

  test "toast stacking token sits above modal stacking token" do
    css = File.read!(css_path())
    tokens = File.read!(tokens_path())

    assert css =~ "serviceradar_ui/priv/css/tokens.css"
    assert tokens =~ "--sr-z-modal: 200;"
    assert tokens =~ "--sr-z-toast: 300;"
    assert css =~ ".sr-toast"
  end

  test "vulnerable assets table scrolls inside the stacked trio card" do
    css = File.read!(css_path())
    panel = File.read!(index_path("vulnerable_assets_panel.ex"))

    assert panel =~ "sr-ops-vuln-assets"
    assert css =~ ~r/\.sr-ops-vuln-assets\s*\{[^}]*overflow:\s*auto/s
    assert css =~ ~r/\.sr-ops-vuln-assets\s*\{[^}]*overscroll-behavior:\s*contain/s
    assert css =~ ~r/\.sr-ops-vuln-assets thead th\s*\{[^}]*position:\s*sticky/s
  end

  test "dashboard index markup never pins a column span" do
    for path <- Path.wildcard(Path.join(index_dir(), "*.ex")) do
      refute File.read!(path) =~ "col-span",
             "#{Path.basename(path)} pins a column span that leaves empty tracks"
    end
  end

  defp css_path do
    # mix test compiles in-tree, so __DIR__ reaches assets/. Bazel copies this
    # file under _tmp/.../test/... and stages css/app.css in runfiles instead.
    Enum.find(
      [
        Path.expand("../../../../assets/css/app.css", __DIR__),
        Path.join(File.cwd!(), "assets/css/app.css"),
        Path.join([
          System.get_env("TEST_SRCDIR") || "",
          System.get_env("TEST_WORKSPACE") || "_main",
          "elixir/web-ng/assets/css/app.css"
        ])
      ],
      &File.exists?/1
    ) ||
      raise "dashboard CSS not staged; declare //elixir/web-ng/assets:css/app.css as test data"
  end

  defp tokens_path do
    Enum.find(
      [
        Path.expand("../../../../../serviceradar_ui/priv/css/tokens.css", __DIR__),
        Path.join(File.cwd!(), "../serviceradar_ui/priv/css/tokens.css"),
        Path.join([
          System.get_env("TEST_SRCDIR") || "",
          System.get_env("TEST_WORKSPACE") || "_main",
          "elixir/serviceradar_ui/priv/css/tokens.css"
        ])
      ],
      &File.exists?/1
    ) ||
      raise "token CSS not staged; declare //elixir/serviceradar_ui:srcs as test data"
  end

  defp index_dir do
    Path.expand("../../../../lib/serviceradar_web_ng_web/live/dashboard_live/index", __DIR__)
  end

  defp index_path(name), do: Path.join(index_dir(), name)
end
