defmodule ServiceRadarWebNGWeb.LogLive.Page do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  import ServiceRadarWebNGWeb.LogLive.AlertsTable, only: [alerts_table: 1]

  import ServiceRadarWebNGWeb.LogLive.Index,
    only: [
      alert_bulk_bar: 1,
      alert_summary: 1,
      alerts_panel_controls: 1,
      event_summary: 1,
      events_panel_controls: 1,
      events_table: 1,
      extract_time_from_query: 1,
      log_panel_controls: 1,
      logs_rollup_warning?: 1,
      logs_rollup_warning_text: 1,
      logs_table: 1,
      metrics_panel_controls: 1,
      metrics_summary: 1,
      panel_live?: 2,
      panel_result_count: 7,
      panel_subtitle: 2,
      panel_title: 2,
      trace_rollup_warning?: 1,
      trace_rollup_warning_text: 1,
      traces_panel_controls: 1
    ]

  import ServiceRadarWebNGWeb.LogLive.LogSummary, only: [log_summary: 1]
  import ServiceRadarWebNGWeb.LogLive.MetricsTable, only: [metrics_table: 1]
  import ServiceRadarWebNGWeb.LogLive.NetflowDetailsModal, only: [netflow_details_modal: 1]
  import ServiceRadarWebNGWeb.LogLive.NetflowPresets, only: [netflow_presets: 1]
  import ServiceRadarWebNGWeb.LogLive.NetflowsTable, only: [netflows_table: 1]
  import ServiceRadarWebNGWeb.LogLive.NetflowSummaryPanel, only: [netflow_summary: 1]
  import ServiceRadarWebNGWeb.LogLive.OtlpPointsView, only: [otlp_points_view: 1]
  import ServiceRadarWebNGWeb.LogLive.TracesSummary, only: [traces_summary: 1]
  import ServiceRadarWebNGWeb.LogLive.TracesTable, only: [traces_table: 1]
  import ServiceRadarWebNGWeb.MetricWindowComponents, only: [metric_window_controls: 1]

  alias ServiceRadarWebNGWeb.Components.EventTypePicker
  alias ServiceRadarWebNGWeb.Components.ServicePicker
  alias ServiceRadarWebNGWeb.Observability.ServiceFilter
  alias ServiceRadarWebNGWeb.ObservabilityPaths

  def render(assigns) do
    pagination = get_in(assigns, [:srql, :pagination]) || %{}

    assigns =
      assigns
      |> assign(:pagination, pagination)
      |> assign_new(:event_type_picker, &EventTypePicker.initial_state/0)

    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} srql={@srql}>
      <div class="sr-observability-page mx-auto max-w-7xl p-6 font-sans">
        <div class="space-y-4">
          <.observability_chrome
            active_pane={@active_tab}
            tab_link_kind="patch"
            tab_paths={ObservabilityPaths.service_carry_paths(@active_tab, Map.get(@srql, :query))}
          />

          <div
            :if={
              @service_filter_allowed? and @service_filter_notice? and
                @active_tab in ServiceFilter.signal_tabs()
            }
            id="service-filter-not-carried"
            role="status"
            class={ui_alert_class("info")}
          >
            <.icon name="hero-information-circle" class="size-5" />
            <div class="text-sm">
              The previous pane's service filter was not carried over: this pane
              cannot express it (trace summaries match exact service names, not
              wildcard patterns).
            </div>
          </div>

          <div :if={@active_tab == "traces" and trace_rollup_warning?(@trace_rollup_status)}>
            <div role="alert" class={ui_alert_class("warning")}>
              <.icon name="hero-exclamation-triangle" class="size-5" />
              <div class="text-sm">
                <div class="font-semibold">Trace rollups need attention</div>
                <div>{trace_rollup_warning_text(@trace_rollup_status)}</div>
              </div>
            </div>
          </div>

          <div :if={@active_tab == "logs" and logs_rollup_warning?(@logs_rollup_status)}>
            <div id="logs-rollup-warning" role="alert" class={ui_alert_class("warning")}>
              <.icon name="hero-exclamation-triangle" class="size-5" />
              <div class="text-sm">
                <div class="font-semibold">Log level rollup unavailable</div>
                <div>{logs_rollup_warning_text(@logs_rollup_status)}</div>
              </div>
            </div>
          </div>

          <ServicePicker.stat_scope_badge
            :if={@service_filter_allowed? and @active_tab in ServiceFilter.signal_tabs()}
            id="service-stats-scope"
            scope={@service_stats_scope}
          />
          <div
            :if={@tab_loading}
            id="observability-tab-loading"
            role="status"
            class="space-y-3 py-6 text-xs text-sr-muted"
          >
            <div class="flex items-center gap-2">
              <.ui_spinner size="sm" />
              <span>Loading...</span>
            </div>
            <div aria-hidden="true" class="space-y-3 animate-pulse">
              <div class="h-12 rounded-sr-control bg-sr-subtle"></div>
              <div class="h-12 rounded-sr-control bg-sr-subtle"></div>
              <div class="h-12 rounded-sr-control bg-sr-subtle"></div>
            </div>
          </div>
          <div id="observability-tab-content" hidden={@tab_loading} class="space-y-4">
            <.log_summary
              :if={@active_tab == "logs"}
              summary={@summary}
              service_scope={@service_stats_scope}
            />
            <.event_summary
              :if={@active_tab == "events"}
              summary={@event_summary}
              query={Map.get(@srql, :query) || ""}
            />
            <.alert_summary :if={@active_tab == "alerts"} summary={@alert_summary} />
            <.traces_summary
              :if={@active_tab == "traces"}
              stats={@trace_stats}
              latency={@trace_latency}
              service_scope={@service_stats_scope}
              time_window={@trace_cards_window}
            />
            <.metrics_summary
              :if={@active_tab == "metrics"}
              stats={@metrics_stats}
              service_scope={@service_stats_scope}
            />
            <.metric_window_controls
              :if={@active_tab == "netflows"}
              id="netflow-window"
              range={extract_time_from_query(@srql[:query] || "") || "last_1h"}
              event="netflow_set_range"
              custom_event="netflow_custom_range"
            />
            <.netflow_summary
              :if={@active_tab == "netflows"}
              timezone={@current_scope.user.timezone}
              summary={@netflow_summary}
              top_talkers={@netflow_top_talkers}
              top_ports={@netflow_top_ports}
              rdns_map={@netflow_rdns_map}
              timeseries={@netflow_timeseries}
              timeseries_compare={@netflow_timeseries_compare}
              timeseries_stacked={@netflow_timeseries_stacked}
              protocol_activity={@netflow_protocol_activity}
              app_activity={@netflow_app_activity}
              frequent_talkers_packets={@netflow_frequent_talkers_packets}
              frequent_talkers_bytes={@netflow_frequent_talkers_bytes}
              geo_heatmap={@netflow_geo_heatmap}
              geo_side={@netflow_geo_side}
              compare_mode={@netflow_compare_mode}
              sankey_prefix={@netflow_sankey_prefix}
              sankey={@netflow_sankey}
              netflow_sankey_edges_json={@netflow_sankey_edges_json}
              stack_mode={@netflow_stack_mode}
              graph_mode={@netflow_graph_mode}
              base_path={Map.get(@srql, :page_path) || "/observability"}
              query={Map.get(@srql, :query, "")}
              limit={@limit}
              compact?={@netflow_compact?}
              talker_cidr={@netflow_talker_cidr}
              view={@netflow_view}
            />

            <.ui_panel :if={@active_tab != "netflows" or @netflow_view in ["explorer", "all"]}>
              <:header>
                <div class="min-w-0">
                  <div class="text-sm font-semibold tracking-tight text-sr-ink">
                    {panel_title(@active_tab, panel_live?(@active_tab, assigns))}
                  </div>
                  <div class="text-xs leading-relaxed text-sr-muted">
                    {panel_subtitle(@active_tab, panel_live?(@active_tab, assigns))}
                  </div>
                </div>

                <.log_panel_controls
                  :if={@active_tab == "logs"}
                  srql={@srql}
                  limit={@limit}
                  live?={@logs_live?}
                  service_filter?={@service_filter_allowed?}
                />
                <.traces_panel_controls
                  :if={@active_tab == "traces"}
                  srql={@srql}
                  limit={@limit}
                  live?={@traces_live?}
                  service_filter?={@service_filter_allowed?}
                />
                <.metrics_panel_controls
                  :if={@active_tab == "metrics"}
                  view={@metrics_view}
                  srql={@srql}
                  limit={@limit}
                  live?={@metrics_live?}
                  service_filter?={@service_filter_allowed?}
                />
                <.events_panel_controls
                  :if={@active_tab == "events"}
                  live?={@events_live?}
                  query={Map.get(@srql, :query) || ""}
                  event_filter?={EventTypePicker.authorized?(@current_scope)}
                />
                <.alerts_panel_controls :if={@active_tab == "alerts"} live?={@alerts_live?} />
                <.netflow_presets
                  :if={@active_tab == "netflows"}
                  srql={@srql}
                  limit={@limit}
                  compact?={@netflow_compact?}
                  talker_cidr={@netflow_talker_cidr}
                  compare_mode={@netflow_compare_mode}
                  geo_side={@netflow_geo_side}
                  sankey_prefix={@netflow_sankey_prefix}
                  stack_mode={@netflow_stack_mode}
                  graph_mode={@netflow_graph_mode}
                  view={@netflow_view}
                  live?={@netflows_live?}
                />
              </:header>

              <.logs_table
                :if={@active_tab == "logs"}
                id="logs"
                logs={@streams.logs}
                query={Map.get(@srql, :query) || ""}
                timezone={@current_scope.user.timezone}
              />
              <.traces_table
                :if={@active_tab == "traces"}
                id="traces"
                traces={@traces}
                query={Map.get(@srql, :query) || ""}
                limit={@limit}
                timezone={@current_scope.user.timezone}
              />
              <div :if={@active_tab == "metrics" and @metrics_view == "samples"}>
                <div
                  id="metrics-pane-label-samples"
                  class="mb-2 text-xs font-semibold uppercase tracking-wide text-sr-muted"
                >
                  Span samples (slow-span exemplars)
                </div>
                <.metrics_table
                  id="metrics"
                  metrics={@metrics}
                  query={Map.get(@srql, :query) || ""}
                  timezone={@current_scope.user.timezone}
                />
              </div>
              <div :if={@active_tab == "metrics" and @metrics_view == "points"}>
                <div
                  id="metrics-pane-label-points"
                  class="mb-2 text-xs font-semibold uppercase tracking-wide text-sr-muted"
                >
                  OTLP metrics
                </div>
                <.otlp_points_view
                  names={@otlp_metric_names}
                  selected={@otlp_selected_metric}
                  series={@otlp_metric_series}
                  srql={@srql}
                  limit={@limit}
                />
              </div>
              <.events_table
                :if={@active_tab == "events"}
                id="events"
                events={@streams.events}
                timezone={@current_scope.user.timezone}
                query={Map.get(@srql, :query) || ""}
              />
              <div
                :if={@active_tab == "alerts" and @alert_evaluation_mode != :active}
                data-testid="alerts-evaluation-not-activated"
                class="mb-3 flex flex-wrap items-center justify-between gap-2 rounded-sr-surface border border-amber-500/30 bg-amber-500/10 px-3 py-2 text-xs text-amber-800 dark:text-amber-200"
              >
                <div class="flex items-center gap-2">
                  <.icon name="hero-exclamation-triangle" class="size-4 shrink-0 text-amber-500" />
                  <span>
                    Alert evaluation is not activated (mode: <code class="font-mono">{@alert_evaluation_mode}</code>). Set
                    <code class="font-mono">core.alertEvaluation.mode=active</code>
                    to evaluate alert rules.
                  </span>
                </div>
                <.link
                  navigate={~p"/settings/rules?#{%{tab: "alerts"}}"}
                  class="font-medium underline underline-offset-2"
                >
                  Alert Rules
                </.link>
              </div>
              <.alert_bulk_bar
                :if={@active_tab == "alerts" and @can_manage_alerts?}
                selection={@alert_selection}
                duration={@alert_bulk_duration}
                result={@alert_bulk_result}
                visible_count={length(@alerts)}
              />
              <.alerts_table
                :if={@active_tab == "alerts"}
                id="alerts"
                alerts={@alerts}
                alert_evaluation_mode={@alert_evaluation_mode}
                selectable?={@can_manage_alerts?}
                selection={@alert_selection}
                timezone={@current_scope.user.timezone}
              />
              <.netflows_table
                :if={@active_tab == "netflows" and @netflow_view in ["explorer", "all"]}
                timezone={@current_scope.user.timezone}
                flows={@netflows}
                rdns_map={@netflow_rdns_map}
                threat_map={@netflow_threat_map}
                base_path={Map.get(@srql, :page_path) || "/observability"}
                query={Map.get(@srql, :query, "")}
                limit={@limit}
                compact?={@netflow_compact?}
                talker_cidr={@netflow_talker_cidr}
                compare_mode={@netflow_compare_mode}
                geo_side={@netflow_geo_side}
                sankey_prefix={@netflow_sankey_prefix}
                stack_mode={@netflow_stack_mode}
                graph_mode={@netflow_graph_mode}
                view={@netflow_view}
              />

              <div
                :if={@active_tab != "metrics" or @metrics_view == "samples"}
                class="mt-4 pt-4 border-t border-sr-line"
              >
                <.ui_pagination
                  prev_cursor={Map.get(@pagination, "prev_cursor")}
                  next_cursor={Map.get(@pagination, "next_cursor")}
                  limit={@limit}
                  current_page={Map.get(assigns, :pagination_page, 1)}
                  result_count={
                    panel_result_count(
                      @active_tab,
                      @logs,
                      @traces,
                      @metrics,
                      @events,
                      @alerts,
                      @netflows
                    )
                  }
                />
              </div>
            </.ui_panel>
          </div>

          <.netflow_details_modal
            :if={@active_tab == "netflows" and is_map(@selected_netflow)}
            timezone={@current_scope.user.timezone}
            flow={@selected_netflow}
            context={@netflow_context}
            base_path={Map.get(@srql, :page_path) || "/observability"}
            query={Map.get(@srql, :query, "")}
            limit={@limit}
            compact?={@netflow_compact?}
            talker_cidr={@netflow_talker_cidr}
            compare_mode={@netflow_compare_mode}
            geo_side={@netflow_geo_side}
            sankey_prefix={@netflow_sankey_prefix}
            stack_mode={@netflow_stack_mode}
            graph_mode={@netflow_graph_mode}
            view={@netflow_view}
            arin_lookup={@netflow_arin_lookup}
          />

          <ServicePicker.service_picker picker={@service_picker} />
          <EventTypePicker.event_type_picker picker={@event_type_picker} />
        </div>
      </div>
    </Layouts.app>
    """
  end
end
