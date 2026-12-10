defmodule ServiceRadarWebNGWeb.LogLive.TabAssigns do
  @moduledoc false

  import Phoenix.Component, only: [assign: 3]

  alias ServiceRadar.Cluster.ClusterStatus
  alias ServiceRadarWebNGWeb.LogLive.EventSummary
  alias ServiceRadarWebNGWeb.LogLive.Index, as: Panel
  alias ServiceRadarWebNGWeb.LogLive.NetflowRuntime
  alias ServiceRadarWebNGWeb.Stats

  def apply(socket, "traces", srql_module) do
    scope = Map.get(socket.assigns, :current_scope)
    query = socket.assigns |> Map.get(:srql, %{}) |> Map.get(:query) |> to_string()
    service_scope = socket |> Panel.service_stats_scope() |> Panel.trace_cards_scope()
    window = Panel.query_time_window(query) || Panel.default_trace_cards_window()
    rollup_status = Task.async(fn -> Stats.trace_rollup_status() end)
    {trace_stats, trace_latency} = Panel.load_trace_summary_cards(srql_module, scope, service_scope, window)

    socket
    |> assign(:service_stats_scope, service_scope)
    |> assign(:trace_stats, trace_stats)
    |> assign(:trace_cards_window, window)
    |> assign(:trace_latency, trace_latency)
    |> assign(:trace_rollup_status, Task.await(rollup_status, :infinity))
    |> assign(:metrics_stats, Panel.empty_metrics_stats())
  end

  def apply(socket, "metrics", srql_module) do
    scope = Map.get(socket.assigns, :current_scope)
    service_scope = Panel.service_stats_scope(socket)
    metrics_stats = Panel.build_metrics_stats(srql_module, scope, service_scope)

    socket
    |> assign(:service_stats_scope, service_scope)
    |> assign(:metrics_stats, metrics_stats)
    |> assign(:trace_stats, Panel.empty_trace_stats())
    |> assign(:trace_latency, Panel.empty_trace_latency())
    |> Panel.apply_otlp_points_assigns(srql_module, scope)
  end

  def apply(socket, "events", _srql_module) do
    query = socket.assigns |> Map.get(:srql, %{}) |> Map.get(:query, "")

    socket
    |> assign(:event_summary, EventSummary.load(query))
    |> assign(:alert_summary, Panel.empty_alert_summary())
    |> assign(:netflow_summary, Panel.empty_netflow_summary())
    |> assign(:trace_stats, Panel.empty_trace_stats())
    |> assign(:trace_latency, Panel.empty_trace_latency())
    |> assign(:metrics_stats, Panel.empty_metrics_stats())
  end

  def apply(socket, "alerts", _srql_module) do
    summary = Stats.alerts_summary()

    socket
    |> assign(:alert_summary, summary)
    |> assign(:alert_evaluation_mode, ClusterStatus.alert_evaluation_mode())
    |> assign(:event_summary, Panel.empty_event_summary())
    |> assign(:netflow_summary, Panel.empty_netflow_summary())
    |> assign(:trace_stats, Panel.empty_trace_stats())
    |> assign(:trace_latency, Panel.empty_trace_latency())
    |> assign(:metrics_stats, Panel.empty_metrics_stats())
  end

  def apply(socket, "netflows", srql_module) do
    scope = Map.get(socket.assigns, :current_scope)
    query = Map.get(socket.assigns.srql, :query)
    tab = socket.assigns.active_tab
    view = Map.get(socket.assigns, :netflow_view, "overview")
    compare_mode = Map.get(socket.assigns, :netflow_compare_mode, "off")
    stack_mode = Map.get(socket.assigns, :netflow_stack_mode, Panel.default_netflow_stack_mode())
    geo_side = Map.get(socket.assigns, :netflow_geo_side, "dst")
    sankey_prefix = Map.get(socket.assigns, :netflow_sankey_prefix, 24)
    talker_cidr = Map.get(socket.assigns, :netflow_talker_cidr)
    netflows = socket.assigns.netflows
    default_timeseries = %{bucket_seconds: 300, points: []}

    # Every loader below is one or more warehouse round trips. Active panels in
    # the first wave run concurrently (bounded by NetflowRuntime) while panels
    # inactive for the current view are skipped entirely.
    first_wave_jobs =
      List.flatten([
        Panel.netflow_panel_job(tab, view, :summary, Panel.empty_netflow_summary(), fn ->
          Panel.maybe_load_netflow_summary(socket, srql_module, scope)
        end),
        Panel.netflow_panel_job(tab, view, :top_talkers, [], fn ->
          Panel.load_netflow_top_talkers(srql_module, query, scope, talker_cidr)
        end),
        Panel.netflow_panel_job(tab, view, :threat_map, %{}, fn ->
          Panel.load_netflow_threat_map(netflows, scope)
        end),
        Panel.netflow_panel_job(tab, view, :top_ports, [], fn ->
          Panel.load_netflow_top_ports(srql_module, query, scope)
        end),
        Panel.netflow_panel_job(tab, view, :timeseries, default_timeseries, fn ->
          Panel.load_netflow_timeseries(srql_module, query, scope)
        end),
        Panel.netflow_panel_job(tab, view, :frequent_talkers_packets, [], fn ->
          Panel.load_netflow_frequent_talkers_packets(srql_module, query, scope)
        end),
        Panel.netflow_panel_job(tab, view, :frequent_talkers_bytes, [], fn ->
          Panel.load_netflow_frequent_talkers_bytes(srql_module, query, scope)
        end),
        Panel.netflow_panel_job(tab, view, :geo_heatmap, [], fn ->
          Panel.load_netflow_geo_heatmap(srql_module, query, scope, geo_side)
        end),
        Panel.netflow_panel_job(tab, view, :sankey, Panel.empty_netflow_sankey(), fn ->
          Panel.load_netflow_sankey(srql_module, query, scope, sankey_prefix)
        end)
      ])

    first_wave = NetflowRuntime.run_concurrently(first_wave_jobs)

    summary = Map.get(first_wave, :summary, Panel.empty_netflow_summary())
    top_talkers = Map.get(first_wave, :top_talkers, [])
    threat_map = Map.get(first_wave, :threat_map, %{})
    top_ports = Map.get(first_wave, :top_ports, [])
    timeseries = Map.get(first_wave, :timeseries, default_timeseries)
    frequent_talkers_packets = Map.get(first_wave, :frequent_talkers_packets, [])
    frequent_talkers_bytes = Map.get(first_wave, :frequent_talkers_bytes, [])
    geo_heatmap = Map.get(first_wave, :geo_heatmap, [])
    sankey = Map.get(first_wave, :sankey, Panel.empty_netflow_sankey())

    bucket_seconds = Map.get(timeseries, :bucket_seconds, 300)
    points = Map.get(timeseries, :points, [])
    empty_series = %{bucket_seconds: bucket_seconds, keys: [], points: [], colors: %{}}
    default_compare = %{bucket_seconds: bucket_seconds, points: []}

    # These need the total series' bucket and points, or the top talkers.
    second_wave_jobs =
      List.flatten([
        Panel.netflow_panel_job(tab, view, :rdns_map, %{}, fn ->
          Panel.load_netflow_rdns_map(netflows, top_talkers, scope)
        end),
        if compare_mode in ["previous", "yesterday"] do
          Panel.netflow_panel_job(tab, view, :timeseries_compare, default_compare, fn ->
            Panel.load_netflow_timeseries_compare(srql_module, query, scope, compare_mode, bucket_seconds)
          end)
        else
          []
        end,
        Panel.netflow_panel_job(tab, view, :stacked_timeseries, empty_series, fn ->
          Panel.load_netflow_timeseries_stacked(
            srql_module,
            query,
            scope,
            bucket_seconds,
            points,
            stack_mode
          )
        end),
        Panel.netflow_panel_job(tab, view, :protocol_activity, empty_series, fn ->
          Panel.load_netflow_protocol_activity(srql_module, query, scope, bucket_seconds, points)
        end),
        Panel.netflow_panel_job(tab, view, :app_activity, empty_series, fn ->
          Panel.load_netflow_app_activity(srql_module, query, scope, bucket_seconds, points)
        end)
      ])

    second_wave = NetflowRuntime.run_concurrently(second_wave_jobs)

    rdns_map = Map.get(second_wave, :rdns_map, %{})
    timeseries_compare = Map.get(second_wave, :timeseries_compare, default_compare)
    timeseries_stacked = Map.get(second_wave, :stacked_timeseries, %{empty_series | bucket_seconds: 300})
    protocol_activity = Map.get(second_wave, :protocol_activity, empty_series)
    app_activity = Map.get(second_wave, :app_activity, empty_series)

    sankey_edges_json =
      try do
        Jason.encode!(Map.get(sankey, :edges, []))
      rescue
        _ -> "[]"
      end

    socket
    |> assign(:netflow_summary, summary)
    |> assign(:netflow_rdns_map, rdns_map)
    |> assign(:netflow_threat_map, threat_map)
    |> assign(:netflow_top_talkers, top_talkers)
    |> assign(:netflow_top_ports, top_ports)
    |> assign(:netflow_timeseries, timeseries)
    |> assign(:netflow_timeseries_compare, timeseries_compare)
    |> assign(:netflow_timeseries_stacked, timeseries_stacked)
    |> assign(:netflow_protocol_activity, protocol_activity)
    |> assign(:netflow_app_activity, app_activity)
    |> assign(:netflow_frequent_talkers_packets, frequent_talkers_packets)
    |> assign(:netflow_frequent_talkers_bytes, frequent_talkers_bytes)
    |> assign(:netflow_geo_heatmap, geo_heatmap)
    |> assign(:netflow_sankey, sankey)
    |> assign(:netflow_sankey_edges_json, sankey_edges_json)
    |> assign(:event_summary, Panel.empty_event_summary())
    |> assign(:alert_summary, Panel.empty_alert_summary())
    |> assign(:trace_stats, Panel.empty_trace_stats())
    |> assign(:trace_latency, Panel.empty_trace_latency())
    |> assign(:metrics_stats, Panel.empty_metrics_stats())
    |> Panel.maybe_auto_open_netflow(scope)
  end

  def apply(socket, _tab, srql_module) do
    scope = Map.get(socket.assigns, :current_scope)
    service_scope = Panel.service_stats_scope(socket)
    {summary, logs_rollup_status} = Panel.maybe_load_log_summary(socket, srql_module, scope, service_scope)

    socket
    |> assign(:summary, summary)
    |> assign(:logs_rollup_status, logs_rollup_status)
    |> assign(:_summary_loaded, true)
    |> assign(:_summary_service_scope, service_scope)
    |> assign(:service_stats_scope, service_scope)
    |> assign(:event_summary, Panel.empty_event_summary())
    |> assign(:alert_summary, Panel.empty_alert_summary())
    |> assign(:netflow_summary, Panel.empty_netflow_summary())
    |> assign(:trace_stats, Panel.empty_trace_stats())
    |> assign(:trace_latency, Panel.empty_trace_latency())
    |> assign(:metrics_stats, Panel.empty_metrics_stats())
  end
end
