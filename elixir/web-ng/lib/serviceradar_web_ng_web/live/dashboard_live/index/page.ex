defmodule ServiceRadarWebNGWeb.DashboardLive.Index.Page do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.DashboardLive.Index.AlertsPanel
  alias ServiceRadarWebNGWeb.DashboardLive.Index.CameraPanel
  alias ServiceRadarWebNGWeb.DashboardLive.Index.Common
  alias ServiceRadarWebNGWeb.DashboardLive.Index.FieldSurveyPanel
  alias ServiceRadarWebNGWeb.DashboardLive.Index.MapPanel
  alias ServiceRadarWebNGWeb.DashboardLive.Index.ObservabilityPanel
  alias ServiceRadarWebNGWeb.DashboardLive.Index.QueryResults
  alias ServiceRadarWebNGWeb.DashboardLive.Index.RumPanel
  alias ServiceRadarWebNGWeb.DashboardLive.Index.ThreatPanel
  alias ServiceRadarWebNGWeb.DashboardLive.Index.VirtualizationPanel
  alias ServiceRadarWebNGWeb.DashboardLive.Index.VulnerableAssetsPanel

  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      current_scope={@current_scope}
      current_path={@current_path}
      srql={@srql}
      shell={:operations}
      hide_breadcrumb
    >
      <QueryResults.render
        :if={is_list(@query_results)}
        rows={@query_results}
        srql={@srql}
        limit={@limit}
        current_page={@pagination_page}
        timezone={@current_scope.user.timezone || "Etc/UTC"}
        selected_result={Map.get(assigns, :selected_query_result)}
        series_rows={Map.get(assigns, :query_result_series, [])}
        series_loading={Map.get(assigns, :query_result_series_loading, false)}
        series_error={Map.get(assigns, :query_result_series_error)}
        chart_mode={Map.get(assigns, :query_result_chart_mode, "auto")}
      />
      <div
        :if={is_nil(@query_results)}
        class="sr-ops-dashboard"
        data-testid="operations-dashboard"
        data-dashboard-modules={Enum.join(@dashboard_modules, " ")}
      >
        <section class="sr-ops-kpi-grid" aria-label="Operational summary">
          <Common.kpi_card
            :for={card <- Common.visible_kpi_cards(@kpi_cards, @camera_summary, @survey_summary)}
            card={card}
          />
        </section>

        <section class="sr-ops-grid-primary">
          <MapPanel.render
            map_view={@map_view}
            dashboard_package_instances={@dashboard_package_instances}
            window_requests={@window_requests}
            netflow_window={@netflow_window}
            window_errors={@window_errors}
            mtr_overlays_error={@mtr_overlays_error}
            traffic_links_window_label={@traffic_links_window_label}
            topology_links_json={@topology_links_json}
            traffic_links_json={@traffic_links_json}
            mtr_overlays_json={@mtr_overlays_json}
            topology_links={@topology_links}
            traffic_links={@traffic_links}
            netflow_state={@module_states.netflow}
            map_stats={@map_stats}
          />
          <ObservabilityPanel.render
            events_window={@events_window}
            window_errors={@window_errors}
            window_requests={@window_requests}
            security_trend={@security_trend}
            security_trend_max={@security_trend_max}
            observability_metrics={@observability_metrics}
            timezone={@current_scope.user.timezone || "Etc/UTC"}
          />
        </section>

        <section class="sr-ops-grid-secondary">
          <FieldSurveyPanel.render
            survey_summary={@survey_summary}
            fieldsurvey_state={@module_states.fieldsurvey}
          />
        </section>

        <section class="sr-ops-grid-trio" aria-label="Asset and threat summary">
          <div class="sr-ops-grid-trio-stack">
            <VulnerableAssetsPanel.render
              vulnerable_assets={@vulnerable_assets}
              vulnerability_service={@vulnerability_service}
            />
            <ThreatPanel.render
              threat_intel_summary={@threat_intel_summary}
              timezone={@current_scope.user.timezone || "Etc/UTC"}
            />
          </div>
          <VirtualizationPanel.render virtualization_summary={@virtualization_summary} />
          <CameraPanel.render
            camera_summary={@camera_summary}
            camera_preview_tiles={@camera_preview_tiles}
            camera_recording_ids={@camera_recording_ids}
          />
        </section>

        <section class="sr-ops-grid-alerts">
          <AlertsPanel.render
            alert_feed={@alert_feed}
            alert_evaluation_mode={@alert_evaluation_mode}
            timezone={@current_scope.user.timezone || "Etc/UTC"}
          />
        </section>

        <RumPanel.render rum_summary={@rum_summary} />
      </div>
    </Layouts.app>
    """
  end
end
