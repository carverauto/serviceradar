defmodule ServiceRadarWebNGWeb.DashboardLive.Index do
  @moduledoc false
  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadarWebNG.Dashboards
  alias ServiceRadarWebNGWeb.CameraAccess
  alias ServiceRadarWebNGWeb.CameraAccessRecheck
  alias ServiceRadarWebNGWeb.CameraMultiview
  alias ServiceRadarWebNGWeb.CameraRelayRecovery
  alias ServiceRadarWebNGWeb.DashboardLive.Data
  alias ServiceRadarWebNGWeb.DashboardLive.Data.RumSummary
  alias ServiceRadarWebNGWeb.DashboardLive.EventRange
  alias ServiceRadarWebNGWeb.DashboardLive.Index.Page
  alias ServiceRadarWebNGWeb.DashboardLive.Index.QueryResultPresenter
  alias ServiceRadarWebNGWeb.DashboardLive.Window
  alias ServiceRadarWebNGWeb.DashboardLive.WindowRefresh
  alias ServiceRadarWebNGWeb.ObservabilityPaths
  alias ServiceRadarWebNGWeb.SRQL.Page, as: SRQLPage

  require Logger

  @camera_preview_limit 4
  # `/dashboard?q=` renders its results as a paginated table: at most one page
  # of rows lives in the assign. It used to allow 50_000 rows per load.
  @query_results_limit 100

  @impl true
  def mount(params, _session, socket) do
    socket =
      socket
      |> assign(:page_title, "Unified Operations Dashboard")
      |> assign(:current_path, "/dashboard")
      |> assign(:camera_preview_tiles, [])
      |> assign(:camera_relay_subscriptions, MapSet.new())
      |> assign(:camera_recording_ids, MapSet.new())
      |> assign(:dashboard_package_instances, [])
      |> assign(:rum_summary, RumSummary.empty())
      |> assign(:query_results, nil)
      |> assign(:srql, %{enabled: false})
      |> reset_query_result_detail()
      |> assign_dashboard(Data.empty())
      |> assign_window_preferences()

    socket =
      if connected?(socket) and Map.get(params, "q") in [nil, ""] do
        start_dashboard_slices(socket)
      else
        socket
      end

    socket =
      if connected?(socket) do
        CameraAccessRecheck.schedule()
        assign(socket, :camera_view_scope, CameraAccessRecheck.view_scope(socket.assigns.current_scope))
      else
        assign(socket, :camera_view_scope, nil)
      end

    {:ok, CameraRelayRecovery.attach(socket, & &1.assigns.camera_preview_tiles, &show_recovered_preview/3)}
  end

  @impl true
  def handle_params(%{"q" => query} = params, uri, socket) when is_binary(query) and query != "" do
    entity = SRQLPage.entity_from_query(query) || "timeseries_metrics"

    {:noreply,
     socket
     |> reset_query_result_detail()
     |> SRQLPage.init(entity)
     |> SRQLPage.load_list(params, uri, :query_results,
       default_limit: @query_results_limit,
       max_limit: @query_results_limit
     )}
  end

  def handle_params(_params, _uri, socket) do
    {:noreply,
     socket
     |> reset_query_result_detail()
     |> assign(query_results: nil, srql: %{enabled: false})}
  end

  @impl true
  def handle_async(:inventory_load, {:ok, slice}, socket) do
    {:noreply, put_sources(socket, slice, loaded: [inventory: true], kpi_loading: [assets: false])}
  end

  def handle_async(:health_load, {:ok, slice}, socket) do
    {:noreply, put_sources(socket, slice, loaded: [health: true], kpi_loading: [network_health: false])}
  end

  def handle_async(:camera_summary_load, {:ok, slice}, socket) do
    {:noreply,
     socket
     |> put_sources(slice, loaded: [camera: true], kpi_loading: [camera: false])
     |> assign_camera_recording_ids()}
  end

  def handle_async(:alerts_summary_load, {:ok, slice}, socket) do
    {:noreply, put_sources(socket, slice, loaded: [siem: true], kpi_loading: [alerts: false, threat: false])}
  end

  def handle_async({:dashboard_window, kind, ref}, {:ok, slice}, socket) do
    if socket.assigns.window_requests[kind] == ref do
      loaded = if kind == "netflow", do: [netflow: true], else: [security_events: true]
      kpi_loading = if kind == "events", do: [events: false, threat: false], else: []
      socket = assign(socket, :window_requests, Map.delete(socket.assigns.window_requests, kind))
      {:noreply, put_sources(socket, slice, loaded: loaded, kpi_loading: kpi_loading)}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:dashboard_window, kind, ref}, {:exit, _reason}, socket) do
    if socket.assigns.window_requests[kind] == ref do
      {updates, loaded} = WindowRefresh.on_failure(kind)
      kpi_loading = if kind == "events", do: [events: false, threat: false], else: []

      socket =
        socket
        |> assign(:window_requests, Map.delete(socket.assigns.window_requests, kind))
        |> assign(
          :window_errors,
          Map.put(socket.assigns.window_errors, kind, "Unable to load this window. Select a window to retry.")
        )
        |> put_sources(updates, loaded: loaded, kpi_loading: kpi_loading)

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  def handle_async(:mtr_load, {:ok, slice}, socket) do
    {:noreply, put_sources(socket, slice, loaded: [mtr: true])}
  end

  def handle_async(:traces_load, {:ok, slice}, socket) do
    {:noreply, put_sources(socket, slice)}
  end

  def handle_async(:sparklines_load, {:ok, slice}, socket) do
    {:noreply, put_sources(socket, slice)}
  end

  def handle_async(:alert_feed_load, {:ok, slice}, socket) do
    {:noreply, put_sources(socket, slice)}
  end

  def handle_async(:threat_intel_load, {:ok, slice}, socket) do
    {:noreply, put_sources(socket, slice)}
  end

  def handle_async(:vulnerable_assets_load, {:ok, slice}, socket) do
    {:noreply, put_sources(socket, slice, loaded: [vulnerable_assets: true])}
  end

  def handle_async(:virtualization_load, {:ok, slice}, socket) do
    {:noreply, put_sources(socket, slice)}
  end

  def handle_async(:camera_previews_open, {:ok, tiles}, socket) when is_list(tiles) do
    Enum.each(tiles, &schedule_camera_preview_refresh/1)

    {:noreply,
     socket
     |> assign(:camera_preview_tiles, tiles)
     |> subscribe_camera_previews(tiles)
     |> assign_camera_recording_ids()}
  end

  def handle_async(:camera_previews_open, {:ok, result}, socket) do
    Logger.warning("Ignoring invalid dashboard camera preview result: #{inspect(result)}")
    {:noreply, assign(socket, :camera_preview_tiles, [])}
  end

  def handle_async(:camera_previews_open, {:exit, reason}, socket) do
    Logger.warning("Dashboard camera preview startup failed: #{inspect(reason)}")
    {:noreply, assign(socket, :camera_preview_tiles, [])}
  end

  def handle_async(:fieldsurvey_summary_load, {:ok, survey_summary}, socket) do
    {:noreply,
     put_sources(socket, %{survey_summary: survey_summary},
       loaded: [fieldsurvey: true],
       kpi_loading: [survey: false]
     )}
  end

  def handle_async(:dashboard_packages_load, {:ok, instances}, socket) do
    {:noreply, assign_dashboard_package_instances(socket, instances)}
  end

  def handle_async(:rum_summary_load, {:ok, rum_summary}, socket) do
    {:noreply, assign(socket, :rum_summary, rum_summary)}
  end

  def handle_async({:query_result_series, ref}, {:ok, {:ok, rows}}, socket) do
    if Map.get(socket.assigns, :query_result_series_ref) == ref do
      {:noreply,
       socket
       |> assign(:query_result_series, rows)
       |> assign(:query_result_series_loading, false)
       |> assign(:query_result_series_error, nil)
       |> assign(:query_result_series_ref, nil)}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:query_result_series, ref}, {:ok, {:error, reason}}, socket) do
    if Map.get(socket.assigns, :query_result_series_ref) == ref do
      {:noreply,
       socket
       |> assign(:query_result_series_loading, false)
       |> assign(:query_result_series_error, to_string(reason))
       |> assign(:query_result_series_ref, nil)}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:query_result_series, ref}, {:exit, _reason}, socket) do
    if Map.get(socket.assigns, :query_result_series_ref) == ref do
      {:noreply,
       socket
       |> assign(:query_result_series_loading, false)
       |> assign(:query_result_series_error, "history query failed")
       |> assign(:query_result_series_ref, nil)}
    else
      {:noreply, socket}
    end
  end

  def handle_async(name, {:exit, reason}, socket) do
    Logger.warning("Dashboard slice #{inspect(name)} failed: #{inspect(reason)}")
    {:noreply, fail_dashboard_slice(socket, name)}
  end

  @impl true
  def render(assigns), do: Page.render(assigns)

  @impl true
  def handle_event("srql_" <> _ = event, params, socket) do
    {:noreply,
     socket
     |> reset_query_result_detail()
     |> SRQLPage.handle_event(event, params, fallback_path: "/dashboard")}
  end

  def handle_event("open_query_result_detail", %{"index" => raw_index}, socket) do
    rows = Map.get(socket.assigns, :query_results) || []

    with {idx, ""} when idx >= 0 <- Integer.parse(to_string(raw_index)),
         row when is_map(row) <- Enum.at(rows, idx) do
      socket =
        socket
        |> cancel_query_result_series()
        |> assign(:selected_query_result, %{index: idx, row: row})
        |> assign(:query_result_chart_mode, "auto")
        |> assign(:query_result_series, [])
        |> assign(:query_result_series_error, nil)
        |> assign(:query_result_series_loading, false)
        |> maybe_fetch_query_result_series(row)

      {:noreply, socket}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("close_query_result_detail", _params, socket) do
    {:noreply, reset_query_result_detail(socket)}
  end

  def handle_event("select_query_result_chart_mode", %{"mode" => mode}, socket) do
    {:noreply, assign(socket, :query_result_chart_mode, QueryResultPresenter.normalize_chart_mode(mode))}
  end

  def handle_event("select_dashboard_window", %{"kind" => kind, "window" => value}, socket)
      when kind in ["netflow", "events"] do
    if Window.valid?(value) do
      key = if kind == "netflow", do: :netflow_window, else: :events_window
      {:noreply, socket |> assign(key, value) |> begin_window_refresh(kind)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("select_dashboard_window", _params, socket), do: {:noreply, socket}

  def handle_event("select_events_range", params, socket) do
    case EventRange.selection(socket.assigns.security_trend, params) do
      {:ok, {start_time, end_time}} ->
        target = ObservabilityPaths.events_range_path(start_time, end_time)
        {:noreply, push_navigate(socket, to: target)}

      :error ->
        {:noreply, socket}
    end
  end

  def handle_event("select_map_view", %{"map_view" => "dashboard:" <> route_slug}, socket) do
    if dashboard_package_route?(socket.assigns.dashboard_package_instances, route_slug) do
      {:noreply, push_navigate(socket, to: ~p"/dashboards/#{route_slug}")}
    else
      {:noreply, assign(socket, :map_view, "netflow")}
    end
  end

  def handle_event("select_map_view", %{"map_view" => map_view}, socket) do
    {:noreply, assign(socket, :map_view, normalize_map_view(map_view))}
  end

  def handle_event("select_map_view", %{"value" => map_view}, socket) do
    handle_event("select_map_view", %{"map_view" => map_view}, socket)
  end

  @impl true
  def handle_info({_ref, {:access_token_present, _field, _result}}, socket) do
    {:noreply, socket}
  end

  def handle_info({:DOWN, _ref, :process, _pid, _reason}, socket) do
    {:noreply, socket}
  end

  # Fallback timer for one preview tile: re-read it and re-arm.
  def handle_info({:refresh_dashboard_camera_relay_session, relay_session_id}, socket) do
    {:noreply, refresh_camera_preview(socket, relay_session_id, rearm: true)}
  end

  # The relay published a state change for a preview tile's session.
  def handle_info({:camera_relay_state, %{relay_session_id: relay_session_id}}, socket)
      when is_binary(relay_session_id) do
    {:noreply, refresh_camera_preview(socket, relay_session_id, rearm: false)}
  end

  def handle_info({:camera_relay_state, _payload}, socket), do: {:noreply, socket}

  def handle_info(:recheck_camera_access, socket) do
    CameraAccessRecheck.schedule()
    {:noreply, recheck_camera_access(socket)}
  end

  # Player channels consume these events from the shared relay topic.
  def handle_info({:camera_relay_webrtc_candidate, _payload}, socket), do: {:noreply, socket}
  def handle_info({:camera_relay_webrtc_closed, _payload}, socket), do: {:noreply, socket}
  def handle_info({:camera_relay_chunk, _payload}, socket), do: {:noreply, socket}
  def handle_info({:camera_relay_viewer_chunk, _payload}, socket), do: {:noreply, socket}

  def handle_info(message, socket) do
    Logger.debug("Ignoring unexpected dashboard message: #{inspect(message, limit: 20, printable_limit: 200)}")
    {:noreply, socket}
  end

  defp dashboard_package_instances(scope) do
    [scope: scope]
    |> Dashboards.enabled_instances()
    |> Enum.filter(&(&1.placement in [:dashboard, :map]))
    |> Enum.sort_by(fn instance ->
      {not instance.is_default, String.downcase(instance.name || instance.route_slug || "")}
    end)
  rescue
    _ -> []
  end

  defp assign_dashboard_package_instances(socket, instances) do
    socket =
      assign(socket, :dashboard_package_instances, instances)

    case Enum.find(instances, &(&1.placement == :map and &1.is_default)) do
      nil -> socket
      instance -> assign(socket, :map_view, "dashboard:#{instance.route_slug}")
    end
  end

  defp dashboard_package_route?(instances, route_slug) when is_binary(route_slug) do
    Enum.any?(instances, &(&1.route_slug == route_slug))
  end

  defp assign_dashboard(socket, dashboard_assigns) when is_map(dashboard_assigns) do
    dashboard_assigns =
      case socket.assigns[:map_view] do
        "dashboard:" <> _route_slug = current_map_view ->
          Map.put(dashboard_assigns, :map_view, current_map_view)

        _other ->
          ensure_valid_map_view(dashboard_assigns)
      end

    Enum.reduce(dashboard_assigns, socket, fn {key, value}, acc ->
      assign(acc, key, value)
    end)
  end

  defp ensure_valid_map_view(assigns) when is_map(assigns) do
    map_view = Map.get(assigns, :map_view, "netflow")

    valid_view =
      if map_view == "netflow" do
        "netflow"
      else
        "netflow"
      end

    Map.put(assigns, :map_view, valid_view)
  end

  defp start_dashboard_slices(socket) do
    scope = socket.assigns.current_scope
    time_window = socket.assigns.time_window

    socket
    |> start_async(:inventory_load, fn -> Data.load_inventory(scope) end)
    |> start_async(:health_load, fn -> Data.load_health(scope, time_window) end)
    |> start_async(:camera_summary_load, fn -> Data.load_camera_summary(scope) end)
    |> start_async(:alerts_summary_load, fn -> Data.load_alerts_summary(scope) end)
    |> start_async(:mtr_load, fn -> Data.load_mtr(time_window) end)
    |> start_async(:traces_load, fn -> Data.load_traces(scope, time_window) end)
    |> start_async(:sparklines_load, fn -> Data.load_sparklines(time_window, scope) end)
    |> start_async(:alert_feed_load, fn -> Data.load_alert_feed(time_window) end)
    |> start_async(:threat_intel_load, fn -> Data.load_threat_intel() end)
    |> start_async(:vulnerable_assets_load, fn -> Data.load_vulnerable_assets() end)
    |> start_async(:virtualization_load, fn -> Data.load_virtualization(scope) end)
    |> start_async(:fieldsurvey_summary_load, fn -> Data.load_survey_summary(scope) end)
    |> start_async(:dashboard_packages_load, fn -> dashboard_package_instances(scope) end)
    |> start_async(:rum_summary_load, fn -> RumSummary.load(scope) end)
    |> maybe_start_camera_previews_async()
    |> begin_window_refresh("netflow")
    |> begin_window_refresh("events")
  end

  defp assign_window_preferences(socket) do
    params = if connected?(socket), do: get_connect_params(socket) || %{}, else: %{}
    preferences = Map.get(params, "dashboard_windows", %{})
    preferences = if is_map(preferences), do: preferences, else: %{}

    socket
    |> assign(:netflow_window, Window.normalize(preferences["netflow"], "netflow"))
    |> assign(:events_window, Window.normalize(preferences["events"], "events"))
    |> assign(:window_requests, %{})
    |> assign(:window_errors, %{})
  end

  defp begin_window_refresh(socket, kind) do
    key = if kind == "netflow", do: :netflow_window, else: :events_window
    window = Window.resolve(socket.assigns[key], kind)
    scope = socket.assigns.current_scope
    ref = make_ref()

    socket =
      case socket.assigns.window_requests[kind] do
        previous when is_reference(previous) -> cancel_async(socket, {:dashboard_window, kind, previous})
        _ -> socket
      end

    {updates, loaded} = WindowRefresh.on_start(kind)

    socket
    |> put_sources(updates, loaded: loaded)
    |> assign(:window_requests, Map.put(socket.assigns.window_requests, kind, ref))
    |> assign(:window_errors, Map.delete(socket.assigns.window_errors, kind))
    |> start_async({:dashboard_window, kind, ref}, fn ->
      if kind == "netflow", do: Data.load_netflow_map(scope, window: window), else: Data.load_event_window(window)
    end)
  end

  defp put_sources(socket, updates, opts \\ []) when is_map(updates) do
    loaded = Map.merge(socket.assigns.loaded, Map.new(Keyword.get(opts, :loaded, [])))
    kpi_loading = Map.merge(socket.assigns.kpi_loading, Map.new(Keyword.get(opts, :kpi_loading, [])))

    socket =
      updates
      |> Enum.reduce(socket, fn {key, value}, acc -> assign(acc, key, value) end)
      |> assign(:loaded, loaded)
      |> assign(:kpi_loading, kpi_loading)

    assign_dashboard(socket, Data.derive(socket.assigns))
  end

  defp fail_dashboard_slice(socket, name) do
    {loaded, kpi_loading} = slice_failure_flags(name)

    put_sources(socket, %{}, loaded: loaded, kpi_loading: kpi_loading)
  end

  defp slice_failure_flags(:inventory_load), do: {[inventory: true], [assets: false]}
  defp slice_failure_flags(:health_load), do: {[health: true], [network_health: false]}
  defp slice_failure_flags(:camera_summary_load), do: {[camera: true], [camera: false]}
  defp slice_failure_flags(:alerts_summary_load), do: {[siem: true], [alerts: false, threat: false]}
  defp slice_failure_flags(:mtr_load), do: {[mtr: true], []}
  defp slice_failure_flags(:vulnerable_assets_load), do: {[vulnerable_assets: true], []}
  defp slice_failure_flags(:fieldsurvey_summary_load), do: {[fieldsurvey: true], [survey: false]}
  defp slice_failure_flags(_name), do: {[], []}

  defp maybe_start_camera_previews_async(socket) do
    if CameraAccess.can_view?(socket.assigns.current_scope) do
      scope = socket.assigns.current_scope

      start_async(socket, :camera_previews_open, fn ->
        CameraMultiview.open_preview_tiles(scope, @camera_preview_limit)
      end)
    else
      socket
    end
  end

  defp refresh_camera_preview(socket, relay_session_id, rearm: rearm?) do
    tiles =
      Enum.flat_map(socket.assigns.camera_preview_tiles, fn tile ->
        if CameraMultiview.session_id(tile) == relay_session_id do
          refreshed = CameraRelayRecovery.refresh_tile(socket, tile)

          if rearm? or CameraMultiview.session_id(refreshed) != relay_session_id,
            do: schedule_camera_preview_refresh(refreshed)

          List.wrap(refreshed)
        else
          [tile]
        end
      end)

    socket
    |> assign(:camera_preview_tiles, tiles)
    |> subscribe_camera_previews(tiles)
  end

  defp recheck_camera_access(socket) do
    scope = socket.assigns.current_scope
    ids = displayed_camera_ids(socket.assigns)
    view_scope = CameraAccessRecheck.view_scope(scope)
    scope_changed? = view_scope != socket.assigns.camera_view_scope

    case CameraAccessRecheck.check(scope, ids) do
      {:ok, %{viewable: viewable, recordings: recordings}} ->
        lost? = not Enum.all?(ids, &MapSet.member?(viewable, &1))

        socket
        |> assign(:camera_recording_ids, recordings)
        |> drop_lost_cameras(viewable, lost?)
        |> reload_camera_summary(view_scope, lost? or scope_changed?)

      :error ->
        reload_camera_summary(socket, view_scope, scope_changed?)
    end
  end

  defp drop_lost_cameras(socket, _viewable, false), do: socket

  defp drop_lost_cameras(socket, viewable, true) do
    summary = socket.assigns.camera_summary
    previews = Enum.reject(socket.assigns.camera_preview_tiles, &CameraAccessRecheck.lost?(&1, viewable))
    summary_tiles = Enum.filter(Map.get(summary, :tiles, []), &MapSet.member?(viewable, &1.id))

    socket
    |> assign(:camera_preview_tiles, previews)
    |> put_sources(%{camera_summary: Map.put(summary, :tiles, summary_tiles)})
  end

  defp reload_camera_summary(socket, _view_scope, false), do: socket

  defp reload_camera_summary(socket, view_scope, true) do
    scope = socket.assigns.current_scope

    sparklines = Map.put(socket.assigns[:sparklines] || %{}, :camera, [])

    socket
    |> assign(:camera_view_scope, view_scope)
    |> put_sources(%{sparklines: sparklines})
    |> start_async(:camera_summary_load, fn -> Data.load_camera_summary(scope) end)
  end

  defp assign_camera_recording_ids(socket) do
    ids = displayed_camera_ids(socket.assigns)
    assign(socket, :camera_recording_ids, CameraAccess.recording_camera_ids(socket.assigns.current_scope, ids))
  end

  defp displayed_camera_ids(assigns) do
    preview_ids = for %{camera_source_id: id} <- assigns.camera_preview_tiles, is_binary(id), do: id
    summary_ids = for %{id: id} <- Map.get(assigns.camera_summary || %{}, :tiles, []), is_binary(id), do: id
    Enum.uniq(preview_ids ++ summary_ids)
  end

  defp show_recovered_preview(socket, shown, tile) do
    if CameraMultiview.session_id(tile) != CameraMultiview.session_id(shown), do: schedule_camera_preview_refresh(tile)
    tiles = Enum.map(socket.assigns.camera_preview_tiles, &if(&1 == shown, do: tile, else: &1))
    socket |> assign(:camera_preview_tiles, tiles) |> subscribe_camera_previews(tiles)
  end

  defp subscribe_camera_previews(socket, tiles) do
    subscribed =
      Enum.reduce(tiles, socket.assigns.camera_relay_subscriptions, &CameraMultiview.subscribe_relay_state(&2, &1))

    assign(socket, :camera_relay_subscriptions, subscribed)
  end

  defp schedule_camera_preview_refresh(tile) do
    case CameraMultiview.session_id(tile) do
      session_id when is_binary(session_id) ->
        Process.send_after(
          self(),
          {:refresh_dashboard_camera_relay_session, session_id},
          CameraMultiview.fallback_refresh_ms()
        )

      _ ->
        :ok
    end
  end

  defp normalize_map_view("dashboard:" <> route_slug) when route_slug != "", do: "dashboard:" <> route_slug

  defp normalize_map_view(_), do: "netflow"

  defp reset_query_result_detail(socket) do
    socket
    |> cancel_query_result_series()
    |> assign(:selected_query_result, nil)
    |> assign(:query_result_chart_mode, "auto")
    |> assign(:query_result_series, [])
    |> assign(:query_result_series_loading, false)
    |> assign(:query_result_series_error, nil)
  end

  defp cancel_query_result_series(socket) do
    case Map.get(socket.assigns, :query_result_series_ref) do
      ref when is_reference(ref) ->
        socket
        |> cancel_async({:query_result_series, ref})
        |> assign(:query_result_series_ref, nil)

      _ ->
        assign(socket, :query_result_series_ref, nil)
    end
  end

  defp maybe_fetch_query_result_series(socket, row) do
    srql = Map.get(socket.assigns, :srql, %{})

    with true <- connected?(socket),
         true <- QueryResultPresenter.metric_row?(srql, row),
         query when is_binary(query) <- QueryResultPresenter.build_series_query(srql, row) do
      scope = socket.assigns.current_scope
      srql_mod = Application.get_env(:serviceradar_web_ng, :srql_module, ServiceRadarWebNG.SRQL)
      ref = make_ref()

      socket
      |> assign(:query_result_series_ref, ref)
      |> assign(:query_result_series_loading, true)
      |> start_async({:query_result_series, ref}, fn ->
        fetch_metric_series(srql_mod, query, scope)
      end)
    else
      _ -> socket
    end
  end

  defp fetch_metric_series(srql_mod, query, scope) do
    case srql_mod.query(query, %{limit: 200, scope: scope}) do
      {:ok, %{"results" => results}} when is_list(results) ->
        {:ok, results}

      {:ok, _other} ->
        {:error, "unexpected response"}

      {:error, reason} when is_binary(reason) ->
        {:error, reason}

      {:error, _reason} ->
        {:error, "unable to load series history"}
    end
  end
end
