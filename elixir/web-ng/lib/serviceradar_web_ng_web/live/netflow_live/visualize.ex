defmodule ServiceRadarWebNGWeb.NetflowLive.Visualize do
  @moduledoc false
  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadarWebNGWeb.NetflowLive.ChartState
  alias ServiceRadarWebNGWeb.NetflowLive.Visualize.ChartData
  alias ServiceRadarWebNGWeb.NetflowLive.Visualize.Config
  alias ServiceRadarWebNGWeb.NetflowLive.Visualize.Events
  alias ServiceRadarWebNGWeb.NetflowLive.Visualize.FlowContext
  alias ServiceRadarWebNGWeb.NetflowLive.Visualize.FlowList
  alias ServiceRadarWebNGWeb.NetflowLive.Visualize.Params
  alias ServiceRadarWebNGWeb.NetflowLive.Visualize.QueryState
  alias ServiceRadarWebNGWeb.NetflowLive.Visualize.View
  alias ServiceRadarWebNGWeb.NetflowVisualize.State, as: NFState
  alias ServiceRadarWebNGWeb.SRQL.Page, as: SRQLPage

  @impl true
  def mount(_params, _session, socket) do
    socket =
      socket
      |> assign(:active_tab, "netflows")
      |> assign(:netflow_viz_state, NFState.default())
      |> assign(:netflow_viz_state_error, nil)
      |> assign(:netflow_chart_keys_json, "[]")
      |> assign(:netflow_chart_points_json, "[]")
      |> assign(:netflow_chart_colors_json, "{}")
      |> assign(:netflow_chart_overlays_json, "[]")
      |> assign(:netflow_chart_empty_state, nil)
      |> assign(:netflow_chart_loading?, false)
      |> assign(:netflow_chart_request_ref, nil)
      |> assign(:netflow_sankey_edges_json, "[]")
      |> assign(:nf_dims_ordered, Config.nf_dims_ordered())
      |> assign(:sankey_src_dims, Config.sankey_src_dims())
      |> assign(:sankey_mid_dims, Config.sankey_mid_dims())
      |> assign(:sankey_dst_dims, Config.sankey_dst_dims())
      |> assign(:limit, Config.default_limit())
      |> assign(:selected_flow, nil)
      |> assign(:selected_flow_context, %{})
      |> assign(:arin_lookup, %{})
      |> assign(:flows, [])
      |> assign(:flows_pagination, %{})
      |> assign(:netflow_flows_loading?, false)
      |> assign(:netflow_flows_request_ref, nil)
      |> assign(:netflow_open_first_pending?, false)
      |> assign(:netflow_open_flow_request_ref, nil)
      |> assign(:rdns_map, %{})
      |> assign(:geo_iso2_map, %{})
      |> assign(:flows_window_label, nil)
      |> SRQLPage.init("flows", default_limit: Config.default_limit())

    {:ok, socket}
  end

  @impl true
  def handle_params(params, uri, socket) do
    state_param = Map.get(params, "nf")

    {state, state_error} =
      case NFState.decode_param(state_param) do
        {:ok, st} -> {st, nil}
        {:error, reason} -> {NFState.default(), reason}
      end

    state = QueryState.normalize_state_for_graph(state)
    q_param = params |> Map.get("q") |> Params.normalize_optional_string()

    socket =
      socket
      |> assign(:netflow_viz_state, state)
      |> assign(:netflow_viz_state_error, state_error)

    if is_nil(q_param) do
      chart_query = QueryState.chart_query_from_state("in:flows", state)

      {:noreply,
       push_patch(socket,
         to:
           Params.build_patch_url(socket, %{
             "q" => chart_query,
             "nf" => Params.nf_param(state)
           })
       )}
    else
      socket =
        FlowList.load_srql_assigns(
          socket,
          q_param,
          uri,
          Params.parse_limit_param(Map.get(params, "limit"))
        )

      if connected?(socket) do
        {:noreply, start_data_loads(socket, q_param, params, state)}
      else
        {:noreply,
         socket
         |> assign(:netflow_chart_loading?, true)
         |> assign(:netflow_flows_loading?, true)}
      end
    end
  end

  @impl true
  def handle_async({:netflow_chart_load, ref}, {:ok, result}, socket) do
    if socket.assigns[:netflow_chart_request_ref] == ref do
      {:noreply,
       socket
       |> assign(:netflow_chart_request_ref, nil)
       |> assign(:netflow_chart_loading?, false)
       |> assign(result)}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:netflow_chart_load, ref}, {:exit, reason}, socket) do
    if socket.assigns[:netflow_chart_request_ref] == ref do
      {:noreply,
       socket
       |> assign(:netflow_chart_request_ref, nil)
       |> assign(:netflow_chart_loading?, false)
       |> assign(:netflow_chart_keys_json, "[]")
       |> assign(:netflow_chart_points_json, "[]")
       |> assign(:netflow_chart_colors_json, "{}")
       |> assign(:netflow_chart_overlays_json, "[]")
       |> assign(:netflow_sankey_edges_json, "[]")
       |> assign(:netflow_chart_empty_state, ChartState.query_error("Chart query", format_exit_reason(reason)))}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:netflow_flows_load, ref}, {:ok, result}, socket) do
    if socket.assigns[:netflow_flows_request_ref] == ref do
      socket =
        socket
        |> assign(:netflow_flows_request_ref, nil)
        |> assign(:netflow_flows_loading?, false)
        |> assign(result)
        |> maybe_start_open_first_flow()

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:netflow_flows_load, ref}, {:exit, _reason}, socket) do
    if socket.assigns[:netflow_flows_request_ref] == ref do
      {:noreply,
       socket
       |> assign(:netflow_flows_request_ref, nil)
       |> assign(:netflow_flows_loading?, false)
       |> assign(:netflow_open_first_pending?, false)
       |> assign(:flows, [])
       |> assign(:flows_pagination, %{})
       |> assign(:rdns_map, %{})
       |> assign(:geo_iso2_map, %{})
       |> assign(:flows_window, nil)}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:netflow_open_flow, ref}, {:ok, context}, socket) do
    if socket.assigns[:netflow_open_flow_request_ref] == ref do
      {:noreply,
       socket
       |> assign(:netflow_open_flow_request_ref, nil)
       |> assign(:selected_flow_context, context)}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:netflow_open_flow, ref}, {:exit, _reason}, socket) do
    if socket.assigns[:netflow_open_flow_request_ref] == ref do
      {:noreply,
       socket
       |> assign(:netflow_open_flow_request_ref, nil)
       |> assign(:selected_flow_context, %{})}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event(event, params, socket), do: Events.handle_event(event, params, socket)

  @impl true
  def render(assigns), do: View.render(assigns)

  defp start_data_loads(socket, q_param, params, state) do
    scope = socket.assigns.current_scope
    flows_query = Map.get(socket.assigns.srql, :query) || q_param
    limit = Map.get(socket.assigns, :limit, Config.default_limit())
    open_first? = Map.get(params, "open") == "first"

    chart_ref = make_ref()
    flows_ref = make_ref()

    socket
    |> cancel_prior_async(:netflow_chart_load, socket.assigns[:netflow_chart_request_ref])
    |> cancel_prior_async(:netflow_flows_load, socket.assigns[:netflow_flows_request_ref])
    |> cancel_prior_async(:netflow_open_flow, socket.assigns[:netflow_open_flow_request_ref])
    |> assign(:netflow_chart_request_ref, chart_ref)
    |> assign(:netflow_flows_request_ref, flows_ref)
    |> assign(:netflow_open_flow_request_ref, nil)
    |> assign(:netflow_chart_loading?, true)
    |> assign(:netflow_flows_loading?, true)
    |> assign(:netflow_chart_empty_state, nil)
    |> assign(:netflow_open_first_pending?, open_first?)
    |> start_async({:netflow_chart_load, chart_ref}, fn ->
      ChartData.fetch_visualize_chart(q_param, state, scope)
    end)
    |> start_async({:netflow_flows_load, flows_ref}, fn ->
      FlowList.fetch_flows_list(flows_query, params, state, scope, limit)
    end)
  end

  defp maybe_start_open_first_flow(socket) do
    if socket.assigns[:netflow_open_first_pending?] do
      socket = assign(socket, :netflow_open_first_pending?, false)

      case List.first(Map.get(socket.assigns, :flows, [])) do
        %{} = selected ->
          open_ref = make_ref()
          scope = socket.assigns.current_scope

          socket
          |> cancel_prior_async(:netflow_open_flow, socket.assigns[:netflow_open_flow_request_ref])
          |> assign(:netflow_open_flow_request_ref, open_ref)
          |> assign(:selected_flow, selected)
          |> assign(:selected_flow_context, %{})
          |> start_async({:netflow_open_flow, open_ref}, fn ->
            FlowContext.load_flow_context(selected, scope)
          end)

        _ ->
          socket
      end
    else
      socket
    end
  end

  defp cancel_prior_async(socket, name, ref) when is_reference(ref), do: cancel_async(socket, {name, ref})
  defp cancel_prior_async(socket, _name, _ref), do: socket

  defp format_exit_reason(reason) when is_binary(reason), do: reason
  defp format_exit_reason(reason), do: inspect(reason)
end
