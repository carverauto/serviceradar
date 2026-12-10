defmodule ServiceRadarWebNGWeb.LogLive.Params do
  @moduledoc false

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [connected?: 1]

  alias ServiceRadarWebNGWeb.Components.ServicePicker
  alias ServiceRadarWebNGWeb.LogLive.Index, as: Panel
  alias ServiceRadarWebNGWeb.ObservabilityPaths
  alias ServiceRadarWebNGWeb.SRQL.Page, as: SRQLPage

  def resolve(params, uri, path, socket) do
    tab =
      ObservabilityPaths.resolve_tab(
        socket.assigns.live_action,
        path,
        params,
        Panel.default_tab_for_path(path)
      )

    params = Panel.maybe_apply_netflow_nf_state(params, tab)
    {entity, _list_key} = Panel.tab_entity(tab)
    {default_limit, max_limit} = Panel.tab_limits(tab)
    params = Panel.maybe_default_netflows_query(params, tab)
    netflow_compact? = Panel.truthy_param?(Map.get(params, "compact"))
    netflow_talker_cidr = Panel.parse_netflow_talker_cidr(Map.get(params, "talker_cidr"))
    netflow_compare_mode = Panel.parse_netflow_compare_mode(Map.get(params, "compare"))
    netflow_geo_side = Panel.parse_netflow_geo_side(Map.get(params, "geo"))
    netflow_sankey_prefix = Panel.parse_netflow_sankey_prefix(Map.get(params, "sankey_prefix"))
    netflow_stack_mode = Panel.parse_netflow_stack_mode(Map.get(params, "stack"))
    netflow_view = Panel.parse_netflow_view(Map.get(params, "view"))
    netflow_auto_open = tab == "netflows" and Panel.truthy_param?(Map.get(params, "open_flow"))
    netflow_viz_state = Panel.extract_netflow_viz_state(params)

    netflow_graph_mode =
      Panel.parse_netflow_graph_mode(Map.get(params, "graph") || Map.get(netflow_viz_state, "graph"))

    metrics_view = if tab == "metrics", do: Panel.parse_metrics_view(Map.get(params, "mview")), else: "samples"

    otlp_selected_metric =
      if tab == "metrics" and metrics_view == "points",
        do: Panel.normalize_string(Map.get(params, "metric"))

    same_tab_query_change =
      socket.assigns[:_initial_load_done] && tab == socket.assigns[:_loaded_tab]

    logs_live? = Panel.next_logs_live_state(socket, tab, params)
    netflows_live? = Panel.next_netflows_live_state(socket, tab, params)
    events_live? = Panel.next_tab_live_state(socket, tab, params, "events", :events_live?)
    traces_live? = Panel.next_tab_live_state(socket, tab, params, "traces", :traces_live?)
    metrics_live? = Panel.next_tab_live_state(socket, tab, params, "metrics", :metrics_live?)
    alerts_live? = Panel.next_tab_live_state(socket, tab, params, "alerts", :alerts_live?)
    log_view_params = if tab == "logs", do: Panel.tracked_log_view_params(params), else: %{}

    # For same-tab query changes (stat card clicks), keep current data visible.
    # For tab switches and initial loads, reset to empty defaults.
    socket =
      if same_tab_query_change do
        socket
        |> assign(:active_tab, tab)
        |> assign(:logs_live?, logs_live?)
        |> assign(:netflows_live?, netflows_live?)
        |> assign(:events_live?, events_live?)
        |> assign(:traces_live?, traces_live?)
        |> assign(:metrics_live?, metrics_live?)
        |> assign(:alerts_live?, alerts_live?)
        |> assign(:current_params, params)
        |> assign(:log_view_params, log_view_params)
        |> assign(:netflow_compact?, netflow_compact?)
        |> assign(:netflow_talker_cidr, netflow_talker_cidr)
        |> assign(:netflow_compare_mode, netflow_compare_mode)
        |> assign(:netflow_geo_side, netflow_geo_side)
        |> assign(:netflow_sankey_prefix, netflow_sankey_prefix)
        |> assign(:netflow_stack_mode, netflow_stack_mode)
        |> assign(:netflow_graph_mode, netflow_graph_mode)
        |> assign(:netflow_view, netflow_view)
        |> assign(:netflow_auto_open, netflow_auto_open)
        |> assign(:netflow_viz_state, netflow_viz_state)
        |> assign(:metrics_view, metrics_view)
        |> assign(:otlp_selected_metric, otlp_selected_metric)
        |> Panel.ensure_srql_entity(entity, default_limit)
        |> SRQLPage.sync_from_params(params, uri,
          default_limit: default_limit,
          max_limit: max_limit
        )
      else
        socket
        |> assign(:active_tab, tab)
        |> assign(:logs_live?, logs_live?)
        |> assign(:netflows_live?, netflows_live?)
        |> assign(:events_live?, events_live?)
        |> assign(:traces_live?, traces_live?)
        |> assign(:metrics_live?, metrics_live?)
        |> assign(:alerts_live?, alerts_live?)
        |> assign(:current_params, params)
        |> assign(:log_view_params, log_view_params)
        |> assign(:logs, [])
        |> assign(:traces, [])
        |> assign(:metrics, [])
        |> assign(:events, [])
        |> assign(:alerts, [])
        |> assign(:netflows, [])
        |> assign(:selected_netflow, nil)
        |> assign(:netflow_context, nil)
        |> assign(:netflow_arin_lookup, %{})
        |> assign(:netflow_top_talkers, [])
        |> assign(:netflow_top_ports, [])
        |> assign(:netflow_timeseries, %{bucket_seconds: 300, points: []})
        |> assign(:netflow_timeseries_compare, %{bucket_seconds: 300, points: []})
        |> assign(:netflow_timeseries_stacked, %{bucket_seconds: 300, points: []})
        |> assign(:netflow_protocol_activity, %{
          bucket_seconds: 300,
          keys: [],
          points: [],
          colors: %{}
        })
        |> assign(:netflow_app_activity, %{
          bucket_seconds: 300,
          keys: [],
          points: [],
          colors: %{}
        })
        |> assign(:netflow_frequent_talkers_packets, [])
        |> assign(:netflow_frequent_talkers_bytes, [])
        |> assign(:netflow_rdns_map, %{})
        |> assign(:netflow_threat_map, %{})
        |> assign(:netflow_compact?, netflow_compact?)
        |> assign(:netflow_talker_cidr, netflow_talker_cidr)
        |> assign(:netflow_compare_mode, netflow_compare_mode)
        |> assign(:netflow_geo_side, netflow_geo_side)
        |> assign(:netflow_geo_heatmap, [])
        |> assign(:netflow_sankey_prefix, netflow_sankey_prefix)
        |> assign(:netflow_sankey, %{edges: [], sources: [], mids: [], dests: []})
        |> assign(:netflow_stack_mode, netflow_stack_mode)
        |> assign(:netflow_graph_mode, netflow_graph_mode)
        |> assign(:netflow_view, netflow_view)
        |> assign(:netflow_auto_open, netflow_auto_open)
        |> assign(:netflow_viz_state, netflow_viz_state)
        |> assign(:metrics_view, metrics_view)
        |> assign(:otlp_selected_metric, otlp_selected_metric)
        |> assign(:otlp_metric_names, [])
        |> assign(:otlp_metric_series, [])
        |> Panel.ensure_srql_entity(entity, default_limit)
        |> SRQLPage.sync_from_params(params, uri,
          default_limit: default_limit,
          max_limit: max_limit
        )
      end

    # A filter change invalidates the selection: the ids that were selected are
    # no longer provably the ids this viewer can currently see.
    socket =
      socket
      |> assign(:alert_selection, MapSet.new())
      |> assign(:alert_bulk_result, nil)
      |> assign(:service_filter_notice?, ObservabilityPaths.service_filter_not_carried?(params))
      |> assign(:service_filter_allowed?, ServicePicker.authorized?(socket.assigns[:current_scope], tab))

    socket =
      if connected?(socket) do
        Panel.dispatch_tab_load(socket, tab, params, uri)
      else
        # Disconnected mount — skip entirely (static HTML is replaced by WebSocket)
        socket
      end

    {:noreply, socket}
  end
end
