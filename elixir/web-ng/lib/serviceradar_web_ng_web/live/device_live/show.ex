defmodule ServiceRadarWebNGWeb.DeviceLive.Show do
  @moduledoc false
  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadar.Inventory.DevicePubSub
  alias ServiceRadar.Observability.MtrPubSub
  alias ServiceRadarWebNG.Gnmi.DeviceCollection
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.Dashboard.Engine
  alias ServiceRadarWebNGWeb.Dashboard.Plugins.Categories, as: CategoriesPlugin
  alias ServiceRadarWebNGWeb.Dashboard.Plugins.Table, as: TablePlugin
  alias ServiceRadarWebNGWeb.DeviceLive.AlertsData
  alias ServiceRadarWebNGWeb.DeviceLive.AnomalyCapacityData
  alias ServiceRadarWebNGWeb.DeviceLive.AnsiblePanelRuntime
  alias ServiceRadarWebNGWeb.DeviceLive.CameraData
  alias ServiceRadarWebNGWeb.DeviceLive.CameraRelayRuntime
  alias ServiceRadarWebNGWeb.DeviceLive.DeviceActionRuntime
  alias ServiceRadarWebNGWeb.DeviceLive.DeviceEditAccess
  alias ServiceRadarWebNGWeb.DeviceLive.DeviceLocationRuntime
  alias ServiceRadarWebNGWeb.DeviceLive.DeviceMountAssigns
  alias ServiceRadarWebNGWeb.DeviceLive.DeviceStateData
  alias ServiceRadarWebNGWeb.DeviceLive.DeviceSupplementalData
  alias ServiceRadarWebNGWeb.DeviceLive.DeviceTabRuntime
  alias ServiceRadarWebNGWeb.DeviceLive.EventsData
  alias ServiceRadarWebNGWeb.DeviceLive.FlowRuntime
  alias ServiceRadarWebNGWeb.DeviceLive.IndexPath
  alias ServiceRadarWebNGWeb.DeviceLive.InterfaceData
  alias ServiceRadarWebNGWeb.DeviceLive.InterfaceRuntime
  alias ServiceRadarWebNGWeb.DeviceLive.MetadataData
  alias ServiceRadarWebNGWeb.DeviceLive.MtrRuntime
  alias ServiceRadarWebNGWeb.DeviceLive.NorthboundInterfaceRuntime
  alias ServiceRadarWebNGWeb.DeviceLive.QueryData
  alias ServiceRadarWebNGWeb.DeviceLive.RemoteAccessData
  alias ServiceRadarWebNGWeb.DeviceLive.SoftwareRuntime
  alias ServiceRadarWebNGWeb.DeviceLive.SourceRetiredData
  alias ServiceRadarWebNGWeb.DeviceLive.SysmonMetrics
  alias ServiceRadarWebNGWeb.DeviceLive.VirtualizationData
  alias ServiceRadarWebNGWeb.MetricWindowComponents
  alias ServiceRadarWebNGWeb.Observability.AnomalyMetricQueries
  alias ServiceRadarWebNGWeb.SRQL.Builder, as: SRQLBuilder
  alias ServiceRadarWebNGWeb.SRQL.Page, as: SRQLPage

  require Logger

  @default_limit 50
  @max_limit 200
  @flows_limit 50
  @logs_limit 50
  @details_supplemental_timeout_ms 3_000
  @tab_supplemental_timeout_ms 15_000
  # Minimum spacing between :device_updated-triggered refreshes of the
  # currently displayed device. Core broadcasts on a global topic for every
  # Ash device update, so busy devices get touched every 30s–2.5min on
  # clustered deployments; without a cooldown each broadcast forced a full
  # reload. Overridable for tests via :device_refresh_cooldown_ms app env.
  @device_refresh_cooldown_ms 30_000
  @slow_device_task_ms 1_500
  @detail_metric_bucket "1m"
  @detail_half_window_seconds 7_200

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      DevicePubSub.subscribe()
      Phoenix.PubSub.subscribe(ServiceRadar.PubSub, DevicePubSub.invalidation_topic())
      Phoenix.PubSub.subscribe(ServiceRadar.PubSub, "agent:commands")
      Phoenix.PubSub.subscribe(ServiceRadar.PubSub, MtrPubSub.topic())
    end

    socket =
      DeviceMountAssigns.assign_defaults(socket,
        default_limit: @default_limit,
        flows_limit: @flows_limit,
        logs_limit: @logs_limit
      )

    {:ok, AnsiblePanelRuntime.assign_defaults(socket)}
  end

  @impl true
  def handle_params(%{"uid" => uid} = params, uri, socket) do
    socket =
      socket
      |> assign(:last_params, params)
      |> assign(:last_uri, uri)
      |> assign(:devices_return_path, devices_return_path(params, socket))

    limit = QueryData.parse_limit(Map.get(params, "limit"), @default_limit, @max_limit)
    # Read tab from URL params, fall back to current or default
    url_tab = Map.get(params, "tab")
    cursor = QueryData.normalize_cursor(Map.get(params, "cursor"))
    mtr_page = QueryData.parse_positive_page(Map.get(params, "mtr_page"))
    mtr_page_size = MtrRuntime.default_page_size()

    requested_tab = DeviceTabRuntime.normalize_requested_tab(url_tab, socket.assigns.active_tab)
    socket = socket |> assign(:mtr_page, mtr_page) |> assign(:mtr_page_size, mtr_page_size)

    cond do
      DeviceTabRuntime.same_device_and_limit?(socket, uid, limit) ->
        DeviceTabRuntime.handle_same_device_params(
          socket,
          uid,
          limit,
          requested_tab,
          cursor,
          srql_module(),
          tab_runtime_opts()
        )

      connected?(socket) ->
        load_device_data(socket, uid, limit, requested_tab, params, uri)

      true ->
        # Disconnected render — show page shell with empty defaults from mount/3
        {:noreply,
         socket
         |> assign(:device_uid, uid)
         |> assign(:limit, limit)
         |> assign(:mtr_page, mtr_page)
         |> assign(:mtr_page_size, mtr_page_size)
         |> assign(:active_tab, requested_tab)}
    end
  end

  @impl true
  def handle_info({:device_created, uid, _device}, socket) do
    maybe_refresh_current_device(socket, uid)
  end

  def handle_info({:device_updated, uid, _device}, socket) do
    maybe_refresh_current_device(socket, uid)
  end

  def handle_info({:device_deleted, uid}, socket) do
    maybe_refresh_current_device(socket, uid)
  end

  def handle_info({:devices_invalidated, uids}, socket) when is_list(uids) do
    if socket.assigns.device_uid in uids,
      do: maybe_refresh_current_device(socket, socket.assigns.device_uid),
      else: {:noreply, socket}
  end

  def handle_info({:availability_history_stored, uids}, socket) when is_list(uids) do
    uid = socket.assigns.device_uid

    if uid in uids,
      do: {:noreply, DeviceTabRuntime.reload_availability(socket, uid, srql_module())},
      else: {:noreply, socket}
  end

  # Trailing refresh scheduled by coalesce_device_refresh/2: a broadcast
  # arrived during the cooldown window, so exactly one deferred refresh runs
  # at cooldown expiry to make the page converge on the latest data.
  def handle_info({:deferred_device_refresh, uid}, socket) do
    socket = assign(socket, :device_refresh_timer, nil)
    maybe_refresh_current_device(socket, uid)
  end

  def handle_info({:command_result, %{command_type: "mtr.run"} = msg}, socket) do
    {:noreply, MtrRuntime.refresh_if_relevant(socket, msg, get_device_ip(socket.assigns.results))}
  end

  def handle_info({:command_ack, %{command_type: "mtr.run"} = msg}, socket) do
    {:noreply, MtrRuntime.refresh_if_relevant(socket, msg, get_device_ip(socket.assigns.results))}
  end

  def handle_info({:command_progress, %{command_type: "mtr.run"} = msg}, socket) do
    {:noreply, MtrRuntime.refresh_if_relevant(socket, msg, get_device_ip(socket.assigns.results))}
  end

  def handle_info({:command_result, %{command_type: "endpoint_inventory." <> _} = msg}, socket) do
    {:noreply, SoftwareRuntime.handle_command_result(socket, msg)}
  end

  def handle_info(:refresh_software, socket) do
    {:noreply, SoftwareRuntime.refresh(socket, socket.assigns.device_uid, socket.assigns.current_scope)}
  end

  def handle_info({:mtr_trace_ingested, event}, socket) do
    {:noreply, MtrRuntime.refresh_if_relevant(socket, event, get_device_ip(socket.assigns.results))}
  end

  def handle_info({:flow_stats_loaded, device_uid, request_ref, stats_bundle}, socket) do
    current_ref = Map.get(socket.assigns, :flow_stats_request_ref)

    if device_uid == socket.assigns.device_uid and request_ref == current_ref do
      {:noreply, apply_flow_stats_bundle(socket, stats_bundle)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:flow_ip_enrichment_loaded, device_uid, request_ref, rdns_map, geo_iso2_map}, socket) do
    current_ref = Map.get(socket.assigns, :flow_ip_request_ref)

    if device_uid == socket.assigns.device_uid and request_ref == current_ref do
      {:noreply, apply_flow_ip_enrichment(socket, rdns_map, geo_iso2_map)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:device_details_loaded, device_uid, request_ref, assigns}, socket) do
    current_ref = Map.get(socket.assigns, :device_details_request_ref)

    if device_uid == socket.assigns.device_uid and request_ref == current_ref do
      {:noreply, apply_device_details_assigns(socket, assigns)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:device_metrics_loaded, device_uid, request_ref, assigns}, socket) do
    current_ref = Map.get(socket.assigns, :device_metrics_request_ref)

    if device_uid == socket.assigns.device_uid and request_ref == current_ref do
      {:noreply, apply_device_metrics_assigns(socket, assigns)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:command_result, _result}, socket), do: {:noreply, socket}
  def handle_info({:command_ack, _ack}, socket), do: {:noreply, socket}
  def handle_info({:command_progress, _progress}, socket), do: {:noreply, socket}

  def handle_info({:refresh_camera_relay_session, relay_session_id}, socket) do
    {:noreply, CameraRelayRuntime.refresh_session(socket, relay_session_id)}
  end

  def handle_info(:recheck_camera_access, socket) do
    {:noreply, CameraRelayRuntime.recheck_access(socket)}
  end

  def handle_info({:flush_interface_metrics, token}, socket) do
    {:noreply, InterfaceRuntime.flush_interface_metrics(socket, token, srql_module())}
  end

  def handle_info({:refresh_gnmi_interface_metrics, uid}, socket) do
    socket = assign(socket, :gnmi_metrics_refresh_timer, nil)

    if uid == socket.assigns.device_uid and
         socket.assigns.active_tab == "interfaces" and
         DeviceTabRuntime.gnmi_streaming_active?(
           socket.assigns.network_interfaces,
           socket.assigns.favorited_interfaces
         ) do
      {:noreply, DeviceTabRuntime.begin_interface_metrics_refresh(socket, uid, srql_module())}
    else
      {:noreply, socket}
    end
  end

  def handle_info(msg, socket) do
    Logger.debug(fn ->
      "[DeviceLive.Show] unhandled message summary: " <> inspect(summarize_unhandled_msg(msg))
    end)

    {:noreply, socket}
  end

  @impl true
  def handle_async({:device_details, device_uid, request_ref}, {:ok, assigns}, socket) do
    current_ref = Map.get(socket.assigns, :device_details_request_ref)

    if device_uid == socket.assigns.device_uid and request_ref == current_ref do
      {:noreply, apply_device_details_assigns(socket, assigns)}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:device_details, device_uid, request_ref}, {:exit, reason}, socket) do
    Logger.warning("Device details task failed for #{device_uid}: #{inspect(reason)}")

    if device_uid == socket.assigns.device_uid and
         request_ref == socket.assigns.device_details_request_ref do
      {:noreply, socket |> assign(:details_loading, false) |> assign(:device_details_request_ref, nil)}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:device_software, device_uid, request_ref}, result, socket) do
    {:noreply, SoftwareRuntime.handle_loaded(socket, device_uid, request_ref, result)}
  end

  def handle_async(:software_ask_hosts, result, socket) do
    {:noreply, SoftwareRuntime.handle_hosts_answer(socket, result)}
  end

  def handle_async({:device_metrics, device_uid, request_ref}, {:ok, assigns}, socket) do
    current_ref = Map.get(socket.assigns, :device_metrics_request_ref)

    if device_uid == socket.assigns.device_uid and request_ref == current_ref do
      {:noreply, apply_device_metrics_assigns(socket, assigns)}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:device_metrics, device_uid, request_ref}, {:exit, reason}, socket) do
    Logger.warning("Device metrics task failed for #{device_uid}: #{inspect(reason)}")

    if device_uid == socket.assigns.device_uid and
         request_ref == socket.assigns.device_metrics_request_ref do
      {:noreply, socket |> assign(:metrics_loading, false) |> assign(:device_metrics_request_ref, nil)}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:device_interfaces, device_uid, request_ref}, {:ok, assigns}, socket) do
    if device_uid == socket.assigns.device_uid and
         request_ref == socket.assigns.interfaces_request_ref do
      interfaces = Map.get(assigns, :network_interfaces, [])
      error = Map.get(assigns, :interfaces_error)

      availability =
        cond do
          is_binary(error) -> :unknown
          interfaces != [] -> :available
          not is_nil(socket.assigns.discovery_job) -> :available
          true -> :unavailable
        end

      socket =
        socket
        |> assign(assigns)
        |> assign(:interfaces_loading, false)
        |> assign(:interfaces_request_ref, nil)
        |> assign(:interface_availability, availability)
        |> assign(:has_ifaces, availability != :unavailable)

      socket = maybe_leave_unavailable_tab(socket, "interfaces", availability)

      socket =
        if socket.assigns.active_tab == "interfaces" and availability != :unavailable do
          DeviceTabRuntime.begin_interface_metrics_refresh(socket, device_uid, srql_module())
        else
          socket
        end

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:device_interfaces, device_uid, request_ref}, {:exit, reason}, socket) do
    Logger.warning("Device interfaces task failed for #{device_uid}: #{inspect(reason)}")

    if device_uid == socket.assigns.device_uid and
         request_ref == socket.assigns.interfaces_request_ref do
      {:noreply,
       socket
       |> assign(
         :interfaces_error,
         "Interface availability could not be confirmed. Retry this tab."
       )
       |> assign(:interfaces_loading, false)
       |> assign(:interfaces_request_ref, nil)
       |> assign(:interface_availability, :unknown)
       |> assign(:has_ifaces, true)}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:device_availability, device_uid, request_ref}, result, socket) do
    {:noreply,
     socket
     |> DeviceTabRuntime.finish_availability_refresh(device_uid, request_ref, result)
     |> DeviceTabRuntime.run_pending_availability_reload(srql_module())}
  end

  def handle_async({:interface_metrics, device_uid, request_ref}, {:ok, metrics}, socket) do
    {:noreply, DeviceTabRuntime.finish_interface_metrics_refresh(socket, device_uid, request_ref, metrics)}
  end

  def handle_async({:interface_metrics, device_uid, request_ref}, {:exit, reason}, socket) do
    Logger.warning("Interface metrics task failed for #{device_uid}: #{inspect(reason)}")

    if device_uid == socket.assigns.device_uid and
         request_ref == socket.assigns.interface_metrics_request_ref do
      {:noreply,
       socket
       |> assign(:interface_metrics, %{
         has_favorited: socket.assigns.favorited_interfaces != MapSet.new(),
         panels: [],
         error: "Failed to load favorited interface metrics",
         favorited_count: MapSet.size(socket.assigns.favorited_interfaces)
       })
       |> assign(:interface_metrics_loading, false)
       |> assign(:interface_metrics_request_ref, nil)
       |> DeviceTabRuntime.schedule_gnmi_live_refresh()}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:gnmi_capabilities_probe, device_uid, request_ref}, {:ok, {:ok, result}}, socket) do
    if device_uid == socket.assigns.device_uid and
         request_ref == socket.assigns.gnmi_probe_request_ref do
      {:noreply,
       socket
       |> assign(:gnmi_probe_loading, false)
       |> assign(:gnmi_probe_request_ref, nil)
       |> assign(:gnmi_probe_error, nil)
       |> assign(:gnmi_probe_result, result)}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:gnmi_capabilities_probe, device_uid, request_ref}, {:ok, {:error, reason}}, socket) do
    if device_uid == socket.assigns.device_uid and
         request_ref == socket.assigns.gnmi_probe_request_ref do
      {:noreply,
       socket
       |> assign(:gnmi_probe_loading, false)
       |> assign(:gnmi_probe_request_ref, nil)
       |> assign(:gnmi_probe_result, nil)
       |> assign(:gnmi_probe_error, format_gnmi_probe_error(reason))}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:gnmi_capabilities_probe, device_uid, request_ref}, {:exit, reason}, socket) do
    Logger.warning("gNMI capability probe crashed for #{device_uid}: #{inspect(reason)}")

    if device_uid == socket.assigns.device_uid and
         request_ref == socket.assigns.gnmi_probe_request_ref do
      {:noreply,
       socket
       |> assign(:gnmi_probe_loading, false)
       |> assign(:gnmi_probe_request_ref, nil)
       |> assign(:gnmi_probe_result, nil)
       |> assign(:gnmi_probe_error, "Capability probe timed out or exited unexpectedly.")}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:device_flows, device_uid, request_ref}, {:ok, {flows, pagination, error}}, socket) do
    if device_uid == socket.assigns.device_uid and request_ref == socket.assigns.flows_request_ref do
      availability =
        cond do
          is_binary(error) -> :unknown
          flows != [] -> :available
          true -> :unavailable
        end

      socket =
        socket
        |> assign(:device_flows, flows)
        |> assign(:flows_pagination, pagination)
        |> assign(:flows_error, error)
        |> assign(:flows_loading, false)
        |> assign(:flows_request_ref, nil)
        |> assign(:flow_availability, availability)
        |> assign(:has_flows, availability != :unavailable)

      socket = maybe_leave_unavailable_tab(socket, "flows", availability)

      socket =
        if socket.assigns.active_tab == "flows" and availability != :unavailable do
          socket
          |> FlowRuntime.begin_stats_refresh(device_uid, srql_module())
          |> FlowRuntime.begin_ip_enrichment(device_uid, flows)
        else
          socket
        end

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:device_flows, device_uid, request_ref}, {:exit, reason}, socket) do
    Logger.warning("Device flows task failed for #{device_uid}: #{inspect(reason)}")

    if device_uid == socket.assigns.device_uid and request_ref == socket.assigns.flows_request_ref do
      {:noreply,
       socket
       |> assign(:flows_error, "Flow availability could not be confirmed. Retry this tab.")
       |> assign(:flows_loading, false)
       |> assign(:flows_request_ref, nil)
       |> assign(:flow_availability, :unknown)
       |> assign(:has_flows, true)}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:flow_stats, device_uid, request_ref}, {:ok, stats_bundle}, socket) do
    current_ref = Map.get(socket.assigns, :flow_stats_request_ref)

    if device_uid == socket.assigns.device_uid and request_ref == current_ref do
      {:noreply, apply_flow_stats_bundle(socket, stats_bundle)}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:flow_stats, device_uid, request_ref}, {:exit, reason}, socket) do
    Logger.warning("Device flow stats task failed for #{device_uid}: #{inspect(reason)}")

    if device_uid == socket.assigns.device_uid and
         request_ref == socket.assigns.flow_stats_request_ref do
      {:noreply, assign(socket, :flow_stats_loading, false)}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:flow_ip_enrichment, device_uid, request_ref}, {:ok, {rdns_map, geo_iso2_map}}, socket) do
    current_ref = Map.get(socket.assigns, :flow_ip_request_ref)

    if device_uid == socket.assigns.device_uid and request_ref == current_ref do
      {:noreply, apply_flow_ip_enrichment(socket, rdns_map, geo_iso2_map)}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:flow_ip_enrichment, device_uid, _request_ref}, {:exit, reason}, socket) do
    Logger.warning("Device flow IP enrichment task failed for #{device_uid}: #{inspect(reason)}")
    {:noreply, socket}
  end

  def handle_async({:device_logs, device_uid, request_ref}, {:ok, {logs, pagination, logs_error}}, socket) do
    if device_uid == socket.assigns.device_uid and request_ref == socket.assigns.logs_request_ref do
      {:noreply,
       socket
       |> assign(:device_logs, logs)
       |> assign(:logs_pagination, pagination)
       |> assign(:logs_error, logs_error)
       |> assign(:logs_loading, false)
       |> assign(:logs_request_ref, nil)
       |> assign(:has_logs, true)}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:device_logs, device_uid, request_ref}, {:exit, reason}, socket) do
    Logger.warning("Device logs task failed for #{device_uid}: #{inspect(reason)}")

    if device_uid == socket.assigns.device_uid and request_ref == socket.assigns.logs_request_ref do
      {:noreply,
       socket
       |> assign(:device_logs, [])
       |> assign(:logs_pagination, %{})
       |> assign(:logs_error, "Failed to load logs")
       |> assign(:logs_loading, false)
       |> assign(:logs_request_ref, nil)
       |> assign(:has_logs, true)}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:device_snmp_traps, device_uid, request_ref}, {:ok, {traps, pagination, error}}, socket) do
    if device_uid == socket.assigns.device_uid and
         request_ref == socket.assigns.snmp_traps_request_ref do
      {:noreply,
       socket
       |> assign(:device_snmp_traps, traps)
       |> assign(:snmp_traps_pagination, pagination)
       |> assign(:snmp_traps_error, error)
       |> assign(:snmp_traps_loading, false)
       |> assign(:snmp_traps_request_ref, nil)
       |> assign(:has_snmp_traps, true)}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:device_snmp_traps, device_uid, request_ref}, {:exit, reason}, socket) do
    Logger.warning("Device SNMP traps task failed for #{device_uid}: #{inspect(reason)}")

    if device_uid == socket.assigns.device_uid and
         request_ref == socket.assigns.snmp_traps_request_ref do
      {:noreply,
       socket
       |> assign(:device_snmp_traps, [])
       |> assign(:snmp_traps_pagination, %{})
       |> assign(:snmp_traps_error, "Failed to load SNMP traps")
       |> assign(:snmp_traps_loading, false)
       |> assign(:snmp_traps_request_ref, nil)
       |> assign(:has_snmp_traps, true)}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:device_events, device_uid, request_ref}, {:ok, {query, result}}, socket) do
    if device_uid == socket.assigns.device_uid and
         request_ref == socket.assigns.events_request_ref do
      {events, error} =
        case result do
          {:ok, events} -> {events, nil}
          {:error, reason} -> {[], reason}
        end

      {:noreply,
       socket
       |> assign(:device_events, events)
       |> assign(:device_events_query, query)
       |> assign(:events_error, error)
       |> assign(:events_loading, false)
       |> assign(:events_request_ref, nil)}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:device_events, device_uid, request_ref}, {:exit, reason}, socket) do
    Logger.warning("Device events task failed for #{device_uid}: #{inspect(reason)}")

    if device_uid == socket.assigns.device_uid and
         request_ref == socket.assigns.events_request_ref do
      {:noreply,
       socket
       |> assign(:device_events, [])
       |> assign(:events_error, "Failed to load events")
       |> assign(:events_loading, false)
       |> assign(:events_request_ref, nil)}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:device_alerts, device_uid, request_ref}, {:ok, result}, socket) do
    if device_uid == socket.assigns.device_uid and
         request_ref == socket.assigns.alerts_request_ref do
      {alerts, error} =
        case result do
          {:ok, alerts} -> {alerts, nil}
          {:error, reason} -> {[], reason}
        end

      {:noreply,
       socket
       |> assign(:device_alerts, alerts)
       |> assign(:alerts_error, error)
       |> assign(:alerts_loading, false)
       |> assign(:alerts_request_ref, nil)}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:device_alerts, device_uid, request_ref}, {:exit, reason}, socket) do
    Logger.warning("Device alerts task failed for #{device_uid}: #{inspect(reason)}")

    if device_uid == socket.assigns.device_uid and
         request_ref == socket.assigns.alerts_request_ref do
      {:noreply,
       socket
       |> assign(:device_alerts, [])
       |> assign(:alerts_error, "Failed to load alerts")
       |> assign(:alerts_loading, false)
       |> assign(:alerts_request_ref, nil)}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:location_address_search, ref}, result, socket) do
    {:noreply, DeviceLocationRuntime.finish_address_search(socket, ref, result)}
  end

  def handle_async(:northbound_interface_actions, {:ok, actions}, socket) when is_list(actions) do
    {:noreply,
     socket
     |> assign(:northbound_interface_actions, actions)
     |> assign(:northbound_interface_actions_loading, false)
     |> assign(:northbound_interface_actions_loaded, true)}
  end

  def handle_async(:northbound_interface_actions, {:exit, reason}, socket) do
    Logger.warning("Failed to load northbound interface actions: #{inspect(reason)}")

    {:noreply,
     socket
     |> assign(:northbound_interface_actions, [])
     |> assign(:northbound_interface_actions_loading, false)
     |> assign(:northbound_interface_actions_loaded, true)}
  end

  defp apply_device_details_assigns(socket, assigns) do
    {requested_tab, device_row, srql_module, scope, params, supplemental_assigns} =
      pop_details_meta(assigns)

    refresh? = Map.get(socket.assigns, :device_load_mode, :full) == :refresh

    supplemental_assigns =
      socket
      |> preserve_virtualization_guests(supplemental_assigns, refresh?)
      |> then(&preserve_loaded_interfaces(socket, &1, refresh?))
      |> then(&preserve_loaded_flows(socket, &1, refresh?))
      |> then(&preserve_loaded_hardware(socket, &1, refresh?))

    socket =
      socket
      |> assign(supplemental_assigns)
      |> assign(:details_loading, false)
      |> assign(:device_details_request_ref, nil)
      |> CameraRelayRuntime.arm_access_recheck()

    resolve_active_tab_after_details(
      socket,
      requested_tab,
      device_row,
      srql_module,
      scope,
      params,
      supplemental_assigns,
      refresh?
    )
  end

  # A PVE node's Guests tab must not flicker off when a same-device refresh
  # transiently fails to reload the virtualization inventory.
  # load_virtualization_summary/2 rescues errors to nil, and a contended guest
  # read can return an empty list — either flips has_virtualization_guests false
  # and unmounts the tab (resolve_active_tab downgrades "guests" -> "details").
  # On a refresh, keep the previously rendered non-empty summary when the
  # incoming batch would otherwise hide the tab. Full loads / device switches
  # (refresh? == false) still swap wholesale so a genuinely guest-less host or a
  # different device never keeps stale guests.
  defp preserve_virtualization_guests(socket, supplemental_assigns, true = _refresh?) do
    incoming_has_guests? = Map.get(supplemental_assigns, :has_virtualization_guests, false)
    current_has_guests? = Map.get(socket.assigns, :has_virtualization_guests, false)
    current_summary = Map.get(socket.assigns, :virtualization_summary)

    if current_has_guests? and not incoming_has_guests? and is_map(current_summary) do
      supplemental_assigns
      |> Map.put(:has_virtualization_guests, true)
      |> Map.put(:virtualization_summary, current_summary)
    else
      supplemental_assigns
    end
  end

  defp preserve_virtualization_guests(_socket, supplemental_assigns, false = _refresh?) do
    supplemental_assigns
  end

  # Same-device refresh can time out the interface/flow tasks in the 15s
  # supplemental batch. An empty incoming list would wipe the already-rendered
  # table and (via resolve_active_tab) bounce the user back to Details.
  defp preserve_loaded_interfaces(socket, supplemental_assigns, true = _refresh?) do
    incoming = Map.get(supplemental_assigns, :network_interfaces, [])
    current = Map.get(socket.assigns, :network_interfaces, [])

    if current != [] and incoming == [] do
      supplemental_assigns
      |> Map.put(:network_interfaces, current)
      |> Map.put(:has_ifaces, true)
      |> Map.put(:interfaces_count, Map.get(socket.assigns, :interfaces_count))
      |> Map.put(
        :interface_availability,
        Map.get(socket.assigns, :interface_availability, :available)
      )
      |> Map.put(:interfaces_error, Map.get(socket.assigns, :interfaces_error))
      |> Map.put(
        :favorited_interfaces,
        Map.get(socket.assigns, :favorited_interfaces, MapSet.new())
      )
      |> Map.put(
        :metrics_enabled_interfaces,
        Map.get(socket.assigns, :metrics_enabled_interfaces, MapSet.new())
      )
    else
      supplemental_assigns
    end
  end

  defp preserve_loaded_interfaces(_socket, supplemental_assigns, false = _refresh?) do
    supplemental_assigns
  end

  defp preserve_loaded_flows(socket, supplemental_assigns, true = _refresh?) do
    incoming = Map.get(supplemental_assigns, :device_flows, [])
    current = Map.get(socket.assigns, :device_flows, [])

    if current != [] and incoming == [] do
      supplemental_assigns
      |> Map.put(:device_flows, current)
      |> Map.put(:has_flows, true)
      |> Map.put(:flow_availability, Map.get(socket.assigns, :flow_availability, :available))
      |> Map.put(:flows_error, Map.get(socket.assigns, :flows_error))
      |> Map.put(:flows_pagination, Map.get(socket.assigns, :flows_pagination, %{}))
    else
      supplemental_assigns
    end
  end

  defp preserve_loaded_flows(_socket, supplemental_assigns, false = _refresh?) do
    supplemental_assigns
  end

  defp preserve_loaded_hardware(socket, supplemental_assigns, true = _refresh?) do
    supplemental_assigns =
      supplemental_assigns
      |> preserve_hardware_health_summary(socket.assigns[:hardware_health_summary])
      |> preserve_availability_heatmap(socket.assigns[:availability_heatmap])

    supplemental_assigns =
      if Map.get(socket.assigns, :has_hardware_health, false) and
           not Map.get(supplemental_assigns, :has_hardware_health, false) do
        supplemental_assigns
        |> Map.put(:has_hardware_health, true)
        |> Map.put(:hardware_sensors, Map.get(socket.assigns, :hardware_sensors, []))
        |> Map.put(:hardware_resources, Map.get(socket.assigns, :hardware_resources, []))
      else
        supplemental_assigns
      end

    if Map.get(socket.assigns, :has_hardware_inventory, false) and
         not Map.get(supplemental_assigns, :has_hardware_inventory, false) do
      supplemental_assigns
      |> Map.put(:has_hardware_inventory, true)
      |> Map.put(:hardware_entities, Map.get(socket.assigns, :hardware_entities, []))
    else
      supplemental_assigns
    end
  end

  defp preserve_loaded_hardware(_socket, supplemental_assigns, false = _refresh?) do
    supplemental_assigns
  end

  defp preserve_hardware_health_summary(supplemental_assigns, current) when is_map(current) do
    case Map.get(supplemental_assigns, :hardware_health_summary) do
      incoming when is_map(incoming) ->
        Map.put(
          supplemental_assigns,
          :hardware_health_summary,
          merge_preserved_health_summary(current, incoming)
        )

      _ ->
        Map.put(supplemental_assigns, :hardware_health_summary, current)
    end
  end

  defp preserve_hardware_health_summary(supplemental_assigns, _current), do: supplemental_assigns

  defp merge_preserved_health_summary(current, incoming) do
    incoming
    |> preserve_summary_pair(:uptime_seconds, :last_reboot_at, current, &is_nil/1)
    |> preserve_flagged_summary_field(:cve_summary, :cve_summary_available, current)
    |> preserve_flagged_summary_field(:open_alerts_count, :open_alerts_available, current)
    |> preserve_non_empty_list_field(:cpu_trends, current)
    |> preserve_non_empty_list_field(:memory_trends, current)
    |> preserve_map_field(:memory_breakdown, current)
  end

  defp preserve_summary_pair(incoming, primary_key, secondary_key, current, missing?) do
    if missing?.(Map.get(incoming, primary_key)) and not missing?.(Map.get(current, primary_key)) do
      incoming
      |> Map.put(primary_key, Map.get(current, primary_key))
      |> Map.put(secondary_key, Map.get(current, secondary_key))
    else
      incoming
    end
  end

  defp preserve_flagged_summary_field(incoming, value_key, available_key, current) do
    if Map.get(incoming, available_key) == false and Map.get(current, available_key) == true do
      incoming
      |> Map.put(value_key, Map.get(current, value_key))
      |> Map.put(available_key, true)
    else
      incoming
    end
  end

  defp preserve_non_empty_list_field(incoming, key, current) do
    incoming_val = Map.get(incoming, key)
    current_val = Map.get(current, key)

    if is_list(current_val) and current_val != [] and
         (not is_list(incoming_val) or incoming_val == []) do
      Map.put(incoming, key, current_val)
    else
      incoming
    end
  end

  defp preserve_map_field(incoming, key, current) do
    if is_map(Map.get(current, key)) and not is_map(Map.get(incoming, key)) do
      Map.put(incoming, key, Map.get(current, key))
    else
      incoming
    end
  end

  defp preserve_availability_heatmap(supplemental_assigns, current) when is_map(current) do
    if is_map(Map.get(supplemental_assigns, :availability_heatmap)) do
      supplemental_assigns
    else
      Map.put(supplemental_assigns, :availability_heatmap, current)
    end
  end

  defp preserve_availability_heatmap(supplemental_assigns, _current), do: supplemental_assigns

  defp pop_details_meta(assigns) do
    requested_tab = Map.get(assigns, :__requested_tab__, "details")
    device_row = Map.get(assigns, :__device_row__)
    srql_module = Map.get(assigns, :__srql_module__, srql_module())
    scope = Map.get(assigns, :__scope__)
    params = Map.get(assigns, :__params__, %{})

    supplemental_assigns =
      Map.drop(assigns, [
        :__requested_tab__,
        :__device_row__,
        :__srql_module__,
        :__scope__,
        :__params__
      ])

    {requested_tab, device_row, srql_module, scope, params, supplemental_assigns}
  end

  # The details tab is fixed, so there is nothing to re-resolve and no
  # tab-specific follow-up loads.
  defp resolve_active_tab_after_details(socket, "details", _row, _srql, _scope, _params, _supp, _refresh?) do
    assign(socket, :active_tab, "details")
  end

  # Other tabs: now that the supplemental batch reported which tabs have data,
  # re-resolve the active tab (it may downgrade to "details") and kick the
  # tab-specific background loads that must run in the LiveView process. On a
  # same-device refresh those follow-up loads preserve the rendered data
  # instead of blanking it while their async results are in flight.
  defp resolve_active_tab_after_details(socket, requested_tab, device_row, srql_module, scope, params, supp, refresh?) do
    active_tab =
      requested_tab
      |> DeviceTabRuntime.resolve_active_tab(
        Map.get(supp, :has_ifaces, false),
        Map.get(supp, :has_flows, false),
        Map.get(supp, :has_logs, false),
        Map.get(supp, :has_mtr, false),
        Map.get(supp, :has_virtualization_guests, false),
        Map.get(supp, :has_snmp_traps, false),
        supp
      )
      |> DeviceTabRuntime.authorize_active_tab(device_row, scope)

    srql =
      QueryData.srql_for_tab_if_needed(
        active_tab,
        socket.assigns.device_uid,
        socket.assigns.limit,
        socket.assigns.srql
      )

    socket
    |> assign(:active_tab, active_tab)
    |> assign(:srql, srql)
    |> DeviceTabRuntime.maybe_reload_availability_for_active_tab(
      active_tab,
      socket.assigns.device_uid,
      srql_module
    )
    |> DeviceTabRuntime.load_routing_and_l2_for_tab(active_tab, socket.assigns.device_uid)
    |> maybe_begin_interface_metrics_refresh(active_tab, socket.assigns.device_uid, srql_module)
    |> DeviceTabRuntime.maybe_load_mtr_for_active_tab(active_tab)
    |> DeviceTabRuntime.maybe_reload_logs_for_active_tab(
      active_tab,
      socket.assigns.device_uid,
      QueryData.normalize_cursor(Map.get(params, "cursor")),
      srql_module,
      tab_runtime_opts() ++ [preserve_rendered: refresh?]
    )
    |> DeviceTabRuntime.maybe_reload_snmp_traps_for_active_tab(
      active_tab,
      socket.assigns.device_uid,
      QueryData.normalize_cursor(Map.get(params, "cursor")),
      srql_module,
      tab_runtime_opts() ++ [preserve_rendered: refresh?]
    )
    |> FlowRuntime.begin_background_loads(
      active_tab,
      socket.assigns.device_uid,
      Map.get(supp, :device_flows, []),
      srql_module,
      preserve_rendered: refresh?
    )
  end

  defp maybe_begin_interface_metrics_refresh(socket, "interfaces", uid, srql_module) do
    DeviceTabRuntime.begin_interface_metrics_refresh(socket, uid, srql_module)
  end

  defp maybe_begin_interface_metrics_refresh(socket, _active_tab, _uid, _srql_module) do
    DeviceTabRuntime.cancel_gnmi_live_refresh(socket)
  end

  defp maybe_leave_unavailable_tab(socket, tab, :unavailable) do
    if socket.assigns.active_tab == tab do
      socket
      |> DeviceTabRuntime.cancel_gnmi_live_refresh()
      |> assign(:active_tab, "details")
      |> push_patch(to: ~p"/devices/#{socket.assigns.device_uid}", replace: true)
    else
      socket
    end
  end

  defp maybe_leave_unavailable_tab(socket, _tab, _availability), do: socket

  defp apply_device_metrics_assigns(socket, assigns) do
    assigns =
      annotate_metric_section_assigns(assigns, Map.get(socket.assigns, :anomaly_capacity_detail))

    socket
    |> assign(assigns)
    |> assign(:metrics_loading, false)
    |> assign(:device_metrics_request_ref, nil)
  end

  defp annotate_metric_section_assigns(assigns, selected_detail) when is_map(assigns) do
    case {Map.get(assigns, :metric_sections), Map.get(assigns, :anomaly_capacity)} do
      {sections, anomaly_capacity} when is_list(sections) and is_map(anomaly_capacity) ->
        selected_row = selected_anomaly_row(selected_detail)

        Map.put(
          assigns,
          :metric_sections,
          SysmonMetrics.annotate_metric_sections(sections, anomaly_capacity, selected_row)
        )

      _ ->
        assigns
    end
  end

  defp annotate_metric_section_assigns(assigns, _selected_detail), do: assigns

  defp selected_anomaly_row(%{kind: kind, row: %{} = row}) when kind in ["anomaly", "capacity_notice"], do: row

  defp selected_anomaly_row(_), do: nil

  defp apply_flow_stats_bundle(socket, stats_bundle) do
    {flow_stats, sparkline_json, proto_json, chart_keys, chart_points, top_talkers_json, top_destinations_json,
     top_peers_json, top_ports_json, top_protocols_json, facets} =
      stats_bundle

    socket
    |> assign(:flow_stats, flow_stats)
    |> assign(:flow_stats_loading, false)
    |> assign(:flow_sparkline_json, sparkline_json)
    |> assign(:flow_proto_json, proto_json)
    |> assign(:flow_chart_keys_json, chart_keys)
    |> assign(:flow_chart_points_json, chart_points)
    |> assign(:flow_top_talkers_json, top_talkers_json)
    |> assign(:flow_top_destinations_json, top_destinations_json)
    |> assign(:flow_top_peers_json, top_peers_json)
    |> assign(:flow_top_ports_json, top_ports_json)
    |> assign(:flow_top_protocols_json, top_protocols_json)
    |> assign(:flow_facets, facets)
  end

  defp apply_flow_ip_enrichment(socket, rdns_map, geo_iso2_map) do
    socket
    |> assign(:rdns_map, rdns_map)
    |> assign(:geo_iso2_map, geo_iso2_map)
  end

  defp summarize_unhandled_msg(msg) when is_tuple(msg) do
    %{kind: :tuple, tuple_size: tuple_size(msg), first: elem(msg, 0)}
  end

  defp summarize_unhandled_msg(msg) when is_map(msg) do
    %{kind: :map, map_size: map_size(msg)}
  end

  defp summarize_unhandled_msg(msg) when is_list(msg) do
    %{kind: :list, length: length(msg)}
  end

  defp summarize_unhandled_msg(msg), do: %{kind: :other, type: msg |> term_type() |> to_string()}

  defp term_type(term) when is_atom(term), do: :atom
  defp term_type(term) when is_binary(term), do: :binary
  defp term_type(term) when is_float(term), do: :float
  defp term_type(term) when is_function(term), do: :function
  defp term_type(term) when is_integer(term), do: :integer
  defp term_type(term) when is_pid(term), do: :pid
  defp term_type(term) when is_port(term), do: :port
  defp term_type(term) when is_reference(term), do: :reference
  defp term_type(term) when is_bitstring(term), do: :bitstring

  # Device lifecycle broadcasts arrive on a global topic for every device in
  # the deployment, so the currently displayed device can be "refreshed" far
  # more often than its data meaningfully changes. Refreshes of the
  # already-loaded device are therefore (a) non-destructive — mode: :refresh
  # keeps the rendered supplemental data on screen while the async batch
  # fetches fresh values — and (b) coalesced: broadcasts are ignored while a
  # refresh is in flight, and rate-limited to one per cooldown window with a
  # single trailing refresh scheduled so the page still converges.
  defp maybe_refresh_current_device(socket, uid) when is_binary(uid) do
    if uid == socket.assigns.device_uid do
      coalesce_device_refresh(socket, uid)
    else
      {:noreply, socket}
    end
  end

  defp maybe_refresh_current_device(socket, _uid), do: {:noreply, socket}

  defp coalesce_device_refresh(socket, uid) do
    cond do
      device_refresh_in_flight?(socket) ->
        {:noreply, socket}

      device_refresh_cooldown_remaining(socket) > 0 ->
        {:noreply, schedule_trailing_device_refresh(socket, uid)}

      true ->
        refresh_current_device(socket, uid)
    end
  end

  defp refresh_current_device(socket, uid) do
    params =
      socket.assigns
      |> Map.get(:last_params, %{})
      |> Map.put("uid", uid)

    uri = Map.get(socket.assigns, :last_uri, "/devices/#{uid}")
    limit = QueryData.parse_limit(Map.get(params, "limit"), socket.assigns.limit, @max_limit)

    requested_tab =
      DeviceTabRuntime.normalize_requested_tab(
        Map.get(params, "tab"),
        socket.assigns.active_tab
      )

    load_device_data(socket, uid, limit, requested_tab, params, uri, mode: :refresh)
  end

  defp device_refresh_in_flight?(socket) do
    is_reference(Map.get(socket.assigns, :device_details_request_ref))
  end

  defp device_refresh_cooldown_remaining(socket) do
    case Map.get(socket.assigns, :device_refresh_last_at) do
      nil ->
        0

      last_at ->
        device_refresh_cooldown_ms() - (System.monotonic_time(:millisecond) - last_at)
    end
  end

  # Cancel/replace any pending trailing timer so rapid broadcast bursts
  # collapse into exactly one deferred refresh at cooldown expiry.
  defp schedule_trailing_device_refresh(socket, uid) do
    socket = cancel_trailing_device_refresh(socket)
    delay = max(device_refresh_cooldown_remaining(socket), 0)
    timer = Process.send_after(self(), {:deferred_device_refresh, uid}, delay)
    assign(socket, :device_refresh_timer, timer)
  end

  defp cancel_trailing_device_refresh(socket) do
    case Map.get(socket.assigns, :device_refresh_timer) do
      nil ->
        socket

      timer ->
        Process.cancel_timer(timer)
        assign(socket, :device_refresh_timer, nil)
    end
  end

  defp device_refresh_cooldown_ms do
    Application.get_env(
      :serviceradar_web_ng,
      :device_refresh_cooldown_ms,
      @device_refresh_cooldown_ms
    )
  end

  defp begin_device_metrics_refresh(socket, uid, srql_module, sysmon_identity, scope) do
    request_ref = make_ref()
    can_view_anomaly_capacity? = RBAC.can?(scope, "observability.alerts.view")
    anomaly_filters = Map.get(socket.assigns, :anomaly_capacity_filters, %{})
    time_range = sysmon_time_range(socket)

    # Remember the resolved identity + range so the range selector can re-run
    # this async load without re-deriving the device identity.
    socket =
      socket
      |> assign(:sysmon_identity, sysmon_identity)
      |> assign(:sysmon_time_range, time_range)
      |> assign(:can_view_anomaly_capacity, can_view_anomaly_capacity?)

    if Application.get_env(:serviceradar_web_ng, :env) == :test do
      assigns =
        srql_module
        |> SysmonMetrics.load_device_metrics(sysmon_identity, scope, time_range)
        |> Map.merge(%{
          can_view_anomaly_capacity: can_view_anomaly_capacity?,
          anomaly_capacity:
            maybe_load_anomaly_capacity(
              can_view_anomaly_capacity?,
              srql_module,
              sysmon_identity,
              scope,
              anomaly_filters
            )
        })

      socket
      |> assign(:device_metrics_request_ref, request_ref)
      |> assign(:metrics_loading, false)
      |> apply_device_metrics_assigns(assigns)
    else
      socket
      |> assign(:device_metrics_request_ref, request_ref)
      |> assign(:metrics_loading, true)
      |> start_async({:device_metrics, uid, request_ref}, fn ->
        srql_module
        |> SysmonMetrics.load_device_metrics(sysmon_identity, scope, time_range)
        |> Map.merge(%{
          can_view_anomaly_capacity: can_view_anomaly_capacity?,
          anomaly_capacity:
            maybe_load_anomaly_capacity(
              can_view_anomaly_capacity?,
              srql_module,
              sysmon_identity,
              scope,
              anomaly_filters
            )
        })
      end)
    end
  end

  # The relative windows are the shared allowlist. An absolute `[start,end]`
  # window comes from the Custom form and is checked for shape before it can
  # reach a query.
  defp sysmon_range?(range) do
    range in MetricWindowComponents.ranges() or MetricWindowComponents.absolute_range?(range)
  end

  defp sysmon_time_range(socket) do
    range = Map.get(socket.assigns, :sysmon_time_range)
    if sysmon_range?(range), do: range, else: MetricWindowComponents.default_range()
  end

  # Switch the sysmon charts to a new window and re-run the metric load using the
  # already-resolved device identity, so the bucket resizes to the range.
  defp apply_sysmon_time_range(socket, range) do
    if not sysmon_range?(range) or range == sysmon_time_range(socket) do
      socket
    else
      socket = assign(socket, :sysmon_time_range, range)

      case Map.get(socket.assigns, :sysmon_identity) do
        identity when is_map(identity) and map_size(identity) > 0 ->
          begin_device_metrics_refresh(
            socket,
            socket.assigns.device_uid,
            srql_module(),
            identity,
            socket.assigns.current_scope
          )

        _ ->
          socket
      end
    end
  end

  defp maybe_load_anomaly_capacity(true, srql_module, sysmon_identity, scope, filters) do
    AnomalyCapacityData.load(srql_module, sysmon_identity, scope, anomaly_load_opts(filters))
  end

  defp maybe_load_anomaly_capacity(false, _srql_module, _sysmon_identity, _scope, _filters) do
    AnomalyCapacityData.empty()
  end

  defp load_device_data(socket, uid, limit, requested_tab, params, uri, opts \\ []) do
    refresh? = Keyword.get(opts, :mode, :full) == :refresh
    default_query = QueryData.default_device_query(uid, limit)

    query = normalized_device_query(params, default_query)

    srql_module = srql_module()
    scope = Map.get(socket.assigns, :current_scope)

    # Phase 1: Main device query (must be first — everything depends on device_row)
    {results, error, viz} = QueryData.execute(srql_module, query, scope)

    page_path = uri |> to_string() |> URI.parse() |> Map.get(:path)
    active_camera_relay_session = CameraRelayRuntime.preserve_active_session(socket, uid)
    last_camera_relay_session = CameraRelayRuntime.preserve_last_session(socket, uid)

    base_srql =
      Map.merge(socket.assigns.srql, %{
        entity: "devices",
        page_path: page_path,
        query: query,
        draft: query,
        error: error,
        viz: viz,
        loading: false
      })

    srql_response = %{"results" => results, "viz" => viz}

    # Resolve the agent linkage once (platform.ocsf_agents device_uid) and tag
    # the device rows so render-time badge predicates never re-query. Panels
    # above are built from the untagged SRQL response, so the virtual keys do
    # not leak into table panels.
    results = DeviceStateData.tag_agent_device(results, uid)

    device_row =
      results
      |> Enum.find(&is_map/1)
      |> MetadataData.enrich_integration_metadata(scope)

    device_ip = get_device_ip(results)
    show_stale = socket.assigns.show_stale_aliases
    request_ref = make_ref()

    supplemental_context = %{
      srql_module: srql_module,
      uid: uid,
      scope: scope,
      params: params,
      requested_tab: requested_tab,
      device_row: device_row,
      device_ip: device_ip,
      show_stale: show_stale,
      include_metrics?: false,
      current_scope: socket.assigns.current_scope
    }

    # Phase 2: render the page shell immediately on the device row alone. Every
    # supplemental panel (availability, virtualization, cameras, interfaces,
    # flows, logs, MTR, …) is template-guarded by safe defaults, so the shell is
    # fully valid before the supplemental batch resolves. The expensive batch is
    # streamed in via start_async/{:device_details} (handle_async →
    # apply_device_details_assigns). active_tab is resolved optimistically to the
    # requested tab and re-resolved once the batch reports which tabs have data.
    socket
    |> cancel_trailing_device_refresh()
    |> assign(:device_refresh_last_at, System.monotonic_time(:millisecond))
    |> assign(:device_load_mode, if(refresh?, do: :refresh, else: :full))
    |> assign(:device_uid, uid)
    |> assign(:limit, limit)
    |> assign(:results, results)
    |> assign(:device_row, device_row)
    |> assign(:source_retirement, SourceRetiredData.load(device_row, scope))
    |> assign(:edit_access, DeviceEditAccess.resolve(scope, uid))
    |> maybe_reset_supplemental_defaults(refresh?)
    |> assign(:active_tab, requested_tab)
    |> assign(
      :panels,
      srql_response
      |> Engine.build_panels()
      |> drop_low_value_categories()
      |> drop_table_panels()
    )
    |> assign(:active_camera_relay_session, active_camera_relay_session)
    |> assign(:last_camera_relay_session, last_camera_relay_session)
    |> assign(:device_snmp_credential, socket.assigns.device_snmp_credential)
    |> assign(:srql, base_srql)
    |> AnsiblePanelRuntime.assign_device_ansible(device_row, uid, scope, refresh?)
    |> assign(:device_details_request_ref, request_ref)
    |> assign(:details_loading, not refresh?)
    |> begin_device_metrics_refresh(
      uid,
      srql_module,
      SysmonMetrics.sysmon_identity(device_row, uid),
      scope
    )
    |> begin_device_details_refresh(uid, request_ref, supplemental_context)
    |> DeviceTabRuntime.maybe_reload_availability_for_active_tab(requested_tab, uid, srql_module)
    |> SoftwareRuntime.refresh(uid, scope)
    |> begin_device_events_refresh(uid, scope)
    |> begin_device_alerts_refresh(uid, scope)
    |> then(&{:noreply, &1})
  end

  # On a same-device refresh (mode: :refresh) keep the currently rendered
  # supplemental data on screen — the async batch swaps in fresh values
  # wholesale when it lands, so the tabs never unmount mid-refresh. Initial
  # mounts and device switches still reset to safe defaults so stale data
  # from a previously viewed device never leaks into the new shell.
  defp maybe_reset_supplemental_defaults(socket, true = _refresh?), do: socket

  defp maybe_reset_supplemental_defaults(socket, false = _refresh?) do
    reset_supplemental_defaults(socket)
  end

  # Reset every supplemental assign to a safe default before the async batch
  # repopulates them. Keeps stale data from a previously viewed device out of
  # the shell while the new batch is in flight.
  defp reset_supplemental_defaults(socket) do
    socket
    |> assign(:deletion_sightings, nil)
    |> assign(:network_interfaces, [])
    |> assign(:interfaces_error, nil)
    |> assign(:has_ifaces, false)
    |> assign(:interfaces_count, nil)
    |> assign(:interface_availability, :checking)
    |> assign(:interfaces_loading, false)
    |> assign(:interfaces_request_ref, nil)
    |> assign(:device_flows, [])
    |> assign(:flows_error, nil)
    |> assign(:flows_pagination, %{})
    |> assign(:has_flows, false)
    |> assign(:flow_availability, :checking)
    |> assign(:flows_loading, false)
    |> assign(:flows_request_ref, nil)
    |> assign(:device_logs, [])
    |> assign(:logs_error, nil)
    |> assign(:logs_pagination, %{})
    |> assign(:logs_loading, false)
    |> assign(:logs_request_ref, nil)
    |> assign(:logs_cursor, nil)
    |> assign(:has_logs, false)
    |> assign(:device_snmp_traps, [])
    |> assign(:snmp_traps_error, nil)
    |> assign(:snmp_traps_pagination, %{})
    |> assign(:snmp_traps_loading, false)
    |> assign(:snmp_traps_request_ref, nil)
    |> assign(:snmp_traps_cursor, nil)
    |> assign(:has_snmp_traps, false)
    |> assign(:has_mtr, false)
    |> assign(:hardware_health_summary, nil)
    |> assign(:availability_heatmap, nil)
    |> assign(:hardware_sensors, [])
    |> assign(:hardware_entities, [])
    |> assign(:hardware_resources, [])
    |> assign(:has_hardware_health, false)
    |> assign(:has_hardware_inventory, false)
    |> assign(:discovery_job, nil)
    |> assign(:favorited_interfaces, MapSet.new())
    |> DeviceTabRuntime.cancel_gnmi_live_refresh()
    |> assign(:interface_metrics, nil)
    |> assign(:interface_metrics_loading, false)
    |> assign(:interface_metrics_request_ref, nil)
    |> assign(:interface_metrics_time_range, nil)
    |> assign(:metrics_enabled_interfaces, MapSet.new())
    |> assign(:ip_aliases, [])
    |> assign(:ip_alias_error, nil)
    |> assign(:availability, nil)
    |> assign(:availability_request_ref, nil)
    |> assign(:availability_request_source, nil)
    |> assign(:agent_availability, [])
    |> assign(:merged_availability, nil)
    |> assign(:composite_verdicts, [])
    |> assign(:healthcheck_summary, nil)
    |> assign(:virtualization_summary, nil)
    |> assign(:has_virtualization_guests, false)
    |> assign(:rdp_desktop_target, nil)
    |> assign(:sweep_results, nil)
    |> assign(:metric_sections, [])
    |> assign(:sysmon_presence, false)
    |> assign(:process_metrics, nil)
    |> assign(:process_metrics_search, "")
    |> assign(:process_metrics_page, 1)
    |> assign(:process_listeners_search, "")
    |> assign(:process_listeners_page, 1)
    |> assign(:camera_sources, [])
    |> assign(:camera_inventory_error, nil)
    |> assign(:sysmon_profile_info, nil)
    |> assign(:available_profiles, [])
    |> assign(:snmp_polling_source, ServiceRadarWebNGWeb.DeviceLive.SNMPPollingSource.empty())
    |> assign(:northbound_device_history, [])
    |> assign(:northbound_device_history_error, nil)
    |> SoftwareRuntime.assign_defaults(loading: true)
    |> assign(:bumblebee_postures, [])
    |> assign(:bumblebee_findings, [])
    |> assign(:bumblebee_error, nil)
    |> assign(:has_bumblebee_exposure, false)
    |> assign(:device_events, [])
    |> assign(:device_events_query, nil)
    |> assign(:events_loading, false)
    |> assign(:events_error, nil)
    |> assign(:events_request_ref, nil)
    |> assign(:device_alerts, [])
    |> assign(:alerts_loading, false)
    |> assign(:alerts_error, nil)
    |> assign(:alerts_request_ref, nil)
  end

  # Loads the full supplemental batch (virtualization, cameras, availability,
  # interfaces, flows, logs, MTR detection, …). In the test env we run it
  # synchronously so LiveViewTest's initial render is fully populated (mirrors
  # begin_device_metrics_refresh); in prod it runs off-process via start_async
  # so handle_params returns immediately after the device row resolves.
  defp begin_device_details_refresh(socket, uid, request_ref, context) do
    if Application.get_env(:serviceradar_web_ng, :env) == :test do
      assigns = load_device_details_assigns(context)
      apply_device_details_assigns(socket, assigns)
    else
      start_async(socket, {:device_details, uid, request_ref}, fn ->
        load_device_details_assigns(context)
      end)
    end
  end

  defp begin_device_events_refresh(socket, uid, scope) do
    request_ref = make_ref()
    srql = srql_module()

    if Application.get_env(:serviceradar_web_ng, :env) == :test do
      {query, result} = EventsData.load_events(srql, uid, scope)

      {events, error} =
        case result do
          {:ok, events} -> {events, nil}
          {:error, reason} -> {[], reason}
        end

      socket
      |> assign(:device_events, events)
      |> assign(:device_events_query, query)
      |> assign(:events_error, error)
      |> assign(:events_loading, false)
      |> assign(:events_request_ref, nil)
    else
      socket
      |> assign(:events_request_ref, request_ref)
      |> assign(:events_loading, true)
      |> start_async({:device_events, uid, request_ref}, fn ->
        EventsData.load_events(srql, uid, scope)
      end)
    end
  end

  defp begin_device_alerts_refresh(socket, uid, scope) do
    request_ref = make_ref()

    if Application.get_env(:serviceradar_web_ng, :env) == :test do
      result = AlertsData.load_alerts(uid, scope)

      {alerts, error} =
        case result do
          {:ok, alerts} -> {alerts, nil}
          {:error, reason} -> {[], reason}
        end

      socket
      |> assign(:device_alerts, alerts)
      |> assign(:alerts_error, error)
      |> assign(:alerts_loading, false)
      |> assign(:alerts_request_ref, nil)
    else
      socket
      |> assign(:alerts_request_ref, request_ref)
      |> assign(:alerts_loading, true)
      |> start_async({:device_alerts, uid, request_ref}, fn ->
        AlertsData.load_alerts(uid, scope)
      end)
    end
  end

  # Runs inside the async task (or synchronously in tests). Returns a plain map
  # of assigns; the follow-up tab resolution and background loads that must run
  # in the LiveView process happen in apply_device_details_assigns/2.
  defp load_device_details_assigns(context) do
    %{
      srql_module: srql_module,
      uid: uid,
      scope: scope,
      device_row: device_row,
      requested_tab: requested_tab
    } = context

    virtualization_summary = VirtualizationData.load_virtualization_summary(scope, uid)

    rdp_desktop_target =
      case RemoteAccessData.rdp_target_for_device(scope, uid) do
        {:ok, target} -> target
        {:error, _reason} -> nil
      end

    {camera_sources, camera_inventory_error} =
      CameraData.load_sources(scope, uid, device_row, &DeviceActionRuntime.format_ash_error/1)

    timeout_ms =
      if requested_tab == "details",
        do: @details_supplemental_timeout_ms,
        else: @tab_supplemental_timeout_ms

    load_context =
      context
      |> Map.put(:virtualization_summary, virtualization_summary)
      |> Map.put(:camera_sources, camera_sources)
      |> Map.put(:camera_inventory_error, camera_inventory_error)
      |> Map.put(:supplemental_timeout_ms, timeout_ms)

    supplemental_assigns =
      DeviceSupplementalData.load(load_context, supplemental_load_opts())

    Map.merge(supplemental_assigns, %{
      rdp_desktop_target: rdp_desktop_target,
      __requested_tab__: Map.get(context, :requested_tab, "details"),
      __device_row__: device_row,
      __srql_module__: srql_module,
      __scope__: scope,
      __params__: Map.get(context, :params, %{})
    })
  end

  defp supplemental_load_opts do
    [
      slow_device_task_ms: @slow_device_task_ms,
      flows_limit: @flows_limit,
      logs_limit: @logs_limit,
      supplemental_timeout_ms: @tab_supplemental_timeout_ms
    ]
  end

  defp tab_runtime_opts do
    [
      flows_limit: @flows_limit,
      logs_limit: @logs_limit
    ]
  end

  defp normalized_device_query(params, default_query) do
    params
    |> Map.get("q", default_query)
    |> to_string()
    |> String.trim()
    |> case do
      "" -> default_query
      other -> other
    end
  end

  @impl true
  def handle_event("srql_change", %{"q" => q}, socket) do
    {:noreply, assign(socket, :srql, Map.put(socket.assigns.srql, :draft, to_string(q)))}
  end

  def handle_event("srql_paginate", params, socket) do
    cursor = QueryData.normalize_cursor(Map.get(params, "cursor"))

    page =
      case Integer.parse(to_string(Map.get(params, "page") || "1")) do
        {n, ""} when n > 0 -> n
        _ -> 1
      end

    uid = socket.assigns.device_uid
    tab = socket.assigns.active_tab

    socket =
      socket
      |> assign(:pagination_page, page)
      |> DeviceTabRuntime.reload_for_active_tab(
        tab,
        uid,
        cursor,
        srql_module(),
        tab_runtime_opts()
      )

    {:noreply, socket}
  end

  def handle_event("srql_reset", _params, socket) do
    page_path = socket.assigns.srql[:page_path] || "/devices/#{socket.assigns.device_uid}"
    query = QueryData.default_device_query(socket.assigns.device_uid, socket.assigns.limit)

    {:noreply, push_patch(socket, to: page_path <> "?" <> URI.encode_query(%{"q" => query}))}
  end

  def handle_event("srql_submit", %{"q" => q}, socket) do
    page_path = socket.assigns.srql[:page_path] || "/devices/#{socket.assigns.device_uid}"

    raw_query =
      q
      |> to_string()
      |> String.trim()
      |> case do
        "" -> to_string(socket.assigns.srql[:query] || "")
        other -> other
      end

    query = SRQLPage.shortcut_query(raw_query)
    entity = SRQLPage.entity_from_query(query)

    # Only stay on `/devices/:uid` when the query is a single-device
    # `in:devices` query scoped via `uid:` or `device_id:` for a device.
    # Broad `in:devices` searches and any other entity (`in:timeseries_metrics`,
    # `in:metrics`, `in:flows`, `in:logs`, etc.) navigate to their owning route.
    single_device? =
      entity in ~w(devices device device_inventory) and
        single_device_filter?(query)

    if single_device? do
      target =
        page_path <> "?" <> URI.encode_query(%{"q" => query, "limit" => socket.assigns.limit})

      {:noreply, push_patch(socket, to: target)}
    else
      {:noreply, SRQLPage.handle_event(socket, "srql_submit", %{"q" => query}, fallback_path: "/devices")}
    end
  end

  def handle_event("toggle_edit", _params, socket) do
    {:noreply, DeviceActionRuntime.toggle_edit(socket)}
  end

  def handle_event("open_location_modal", _params, socket) do
    {:noreply, DeviceLocationRuntime.open_modal(socket)}
  end

  def handle_event("close_location_modal", _params, socket) do
    {:noreply, DeviceLocationRuntime.close_modal(socket)}
  end

  def handle_event("device_location_map_pick", params, socket) do
    {:noreply, DeviceLocationRuntime.handle_map_pick(socket, params)}
  end

  def handle_event("location_form_change", %{"location" => params}, socket) do
    {:noreply, DeviceLocationRuntime.handle_form_change(socket, params)}
  end

  def handle_event("location_address_search", %{"query" => query}, socket) do
    {:noreply, DeviceLocationRuntime.handle_address_search(socket, query)}
  end

  def handle_event("select_location_suggestion", %{"index" => index}, socket) do
    {:noreply, DeviceLocationRuntime.select_suggestion(socket, index)}
  end

  def handle_event("save_device_location", %{"location" => params}, socket) do
    {:noreply, DeviceLocationRuntime.save(socket, params)}
  end

  def handle_event("clear_device_location", _params, socket) do
    {:noreply, DeviceLocationRuntime.clear(socket)}
  end

  def handle_event("delete_device", _params, socket) do
    {:noreply, DeviceActionRuntime.delete_device(socket)}
  end

  def handle_event("restore_device", _params, socket) do
    {:noreply, DeviceActionRuntime.restore_device(socket)}
  end

  def handle_event("mark_device_active", _params, socket) do
    {:noreply, DeviceActionRuntime.mark_active(socket, true)}
  end

  def handle_event("mark_device_inactive", _params, socket) do
    {:noreply, DeviceActionRuntime.mark_active(socket, false)}
  end

  def handle_event("toggle_aliases", _params, socket) do
    {:noreply, DeviceActionRuntime.toggle_aliases(socket)}
  end

  def handle_event("set_availability_source", %{"agent_id" => agent_id}, socket) do
    {:noreply, DeviceActionRuntime.set_availability_source(socket, agent_id)}
  end

  def handle_event(
        "open_camera_relay",
        %{"camera_source_id" => camera_source_id, "stream_profile_id" => stream_profile_id},
        socket
      ) do
    {:noreply, DeviceActionRuntime.open_camera_relay(socket, camera_source_id, stream_profile_id)}
  end

  def handle_event("close_camera_relay", _params, socket) do
    {:noreply, DeviceActionRuntime.close_camera_relay(socket)}
  end

  def handle_event("ansible_launch_open", _params, socket) do
    {:noreply, AnsiblePanelRuntime.open_launch(socket)}
  end

  def handle_event("ansible_launch_close", _params, socket) do
    {:noreply, AnsiblePanelRuntime.close_launch(socket)}
  end

  def handle_event("ansible_launch_change", params, socket) do
    {:noreply, AnsiblePanelRuntime.change_launch(socket, params)}
  end

  def handle_event("ansible_launch", params, socket) do
    {:noreply, AnsiblePanelRuntime.launch(socket, params)}
  end

  def handle_event("validate_device", %{"device" => params}, socket) do
    {:noreply, DeviceActionRuntime.validate_device(socket, params)}
  end

  def handle_event("save_device", %{"device" => params}, socket) do
    {:noreply, DeviceActionRuntime.save_device(socket, params)}
  end

  def handle_event("snmp_form_change", %{"snmp" => params}, socket) do
    {:noreply, DeviceActionRuntime.change_snmp_form(socket, params)}
  end

  def handle_event("save_snmp_credentials", %{"snmp" => params}, socket) do
    {:noreply, DeviceActionRuntime.save_snmp_credentials(socket, params)}
  end

  def handle_event("clear_snmp_credentials", _params, socket) do
    {:noreply, DeviceActionRuntime.clear_snmp_credentials(socket)}
  end

  def handle_event("sysmon_set_range", %{"range" => range}, socket) do
    {:noreply, apply_sysmon_time_range(socket, range)}
  end

  def handle_event("sysmon_set_custom_range", %{"window" => params}, socket) do
    case MetricWindowComponents.custom_range(params) do
      {:ok, range} -> {:noreply, apply_sysmon_time_range(socket, range)}
      {:error, message} -> {:noreply, put_flash(socket, :error, message)}
    end
  end

  def handle_event("switch_tab", %{"tab" => tab}, socket) do
    tab = DeviceTabRuntime.resolve_active_tab(socket, tab)

    srql =
      QueryData.srql_for_tab(
        tab,
        socket.assigns.device_uid,
        socket.assigns.limit,
        socket.assigns.srql
      )

    # Update URL with tab parameter for shareable/bookmarkable links
    path =
      IndexPath.show_path(socket.assigns.device_uid,
        tab: tab,
        return_to: socket.assigns.devices_return_path
      )

    uid = socket.assigns.device_uid

    socket =
      socket
      |> DeviceTabRuntime.reload_for_active_tab(tab, uid, nil, srql_module(), tab_runtime_opts())
      |> DeviceTabRuntime.maybe_load_mtr_for_active_tab(tab)

    {:noreply,
     socket
     |> assign(:active_tab, tab)
     |> assign(:srql, srql)
     |> push_patch(to: path, replace: true)}
  end

  def handle_event("switch_l2_subtab", %{"subtab" => subtab}, socket) when subtab in ~w(vlans stp arp fdb neighbours) do
    if RBAC.can?(socket.assigns[:current_scope], "devices.view") do
      socket =
        socket
        |> assign(:l2_subtab, subtab)
        |> DeviceTabRuntime.load_l2_data(socket.assigns.device_uid, subtab: subtab)

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  def handle_event("paginate_l2", %{"subtab" => subtab, "page" => page}, socket)
      when subtab in ~w(vlans stp arp fdb neighbours) do
    if RBAC.can?(socket.assigns[:current_scope], "devices.view") do
      socket =
        DeviceTabRuntime.load_l2_data(socket, socket.assigns.device_uid,
          subtab: subtab,
          page: page
        )

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  def handle_event("paginate_routing", %{"section" => section, "page" => page}, socket)
      when section in ~w(bgp igp bfd l2vpn) do
    if RBAC.can?(socket.assigns[:current_scope], "observability.events.view") do
      socket =
        DeviceTabRuntime.load_routing_data(socket, socket.assigns.device_uid,
          section: section,
          page: page
        )

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  def handle_event("set_interface_metrics_time_range", %{"range" => range}, socket)
      when range in ~w(last_15m last_1h last_6h last_24h) do
    socket =
      socket
      |> assign(:interface_metrics_time_range, range)
      |> DeviceTabRuntime.begin_interface_metrics_refresh(
        socket.assigns.device_uid,
        srql_module(),
        force: true
      )

    {:noreply, socket}
  end

  def handle_event("set_interface_metrics_time_range", _params, socket) do
    {:noreply, socket}
  end

  def handle_event("run_mtr", _params, socket) do
    device_ip = get_device_ip(socket.assigns.results)

    with {:ok, scope} <- RBAC.authorize_current(socket.assigns.current_scope, ["scans.execute"]),
         {:ok, queued_on} <- MtrRuntime.queue_trace(socket, device_ip, actor: scope.user) do
      {:noreply,
       socket
       |> put_flash(:info, "MTR trace queued on #{queued_on}")
       |> MtrRuntime.load_traces(device_ip)}
    else
      {:error, :permission_revoked} ->
        {:noreply, put_flash(socket, :error, "You do not have permission to run MTR traces")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, reason)}
    end
  end

  def handle_event("software_" <> _ = event, params, socket) do
    {:noreply, SoftwareRuntime.handle_event(event, params, socket)}
  end

  def handle_event("process_listeners_search", %{"search" => search}, socket) do
    {:noreply,
     socket
     |> assign(:process_listeners_search, to_string(search))
     |> assign(:process_listeners_page, 1)}
  end

  def handle_event("process_listeners_prev_page", _params, socket) do
    {:noreply, assign(socket, :process_listeners_page, max(socket.assigns.process_listeners_page - 1, 1))}
  end

  def handle_event("process_listeners_next_page", _params, socket) do
    {:noreply, assign(socket, :process_listeners_page, socket.assigns.process_listeners_page + 1)}
  end

  def handle_event("process_metrics_search", %{"search" => search}, socket) do
    {:noreply,
     socket
     |> assign(:process_metrics_search, to_string(search))
     |> assign(:process_metrics_page, 1)}
  end

  def handle_event("process_metrics_prev_page", _params, socket) do
    {:noreply, assign(socket, :process_metrics_page, max(socket.assigns.process_metrics_page - 1, 1))}
  end

  def handle_event("process_metrics_next_page", _params, socket) do
    {:noreply, assign(socket, :process_metrics_page, socket.assigns.process_metrics_page + 1)}
  end

  def handle_event("anomaly_findings_prev_page", _params, socket) do
    cursor = get_in(socket.assigns, [:anomaly_capacity, :anomaly_pagination, "prev_cursor"])
    {:noreply, reload_anomaly_capacity_page(socket, cursor, -1)}
  end

  def handle_event("anomaly_findings_next_page", _params, socket) do
    cursor = get_in(socket.assigns, [:anomaly_capacity, :anomaly_pagination, "next_cursor"])
    {:noreply, reload_anomaly_capacity_page(socket, cursor, 1)}
  end

  def handle_event("anomaly_findings_filter", %{"anomaly_filters" => filters}, socket) do
    filters = normalize_anomaly_filters(filters)
    {:noreply, reload_anomaly_capacity_first_page(socket, filters)}
  end

  def handle_event("anomaly_findings_filter", _params, socket), do: {:noreply, socket}

  def handle_event("open_anomaly_capacity_detail", %{"kind" => kind, "index" => raw_index}, socket) do
    with {index, ""} <- Integer.parse(raw_index),
         rows when is_list(rows) <-
           anomaly_capacity_detail_rows(socket.assigns.anomaly_capacity, kind),
         %{} = row <- Enum.at(rows, index) do
      detail = AnomalyCapacityData.detail(kind, row, socket.assigns.current_scope)
      detail_metric_sections = load_anomaly_capacity_detail_metric_sections(socket, detail)

      {:noreply,
       socket
       |> assign(:anomaly_capacity_detail, detail)
       |> assign(:selected_anomaly_capacity_detail, detail)
       |> assign(:anomaly_capacity_detail_metric_sections, detail_metric_sections)
       |> assign(
         :metric_sections,
         SysmonMetrics.annotate_metric_sections(
           Map.get(socket.assigns, :metric_sections),
           Map.get(socket.assigns, :anomaly_capacity),
           selected_anomaly_row(detail)
         )
       )}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("close_anomaly_capacity_detail", _params, socket) do
    {:noreply,
     socket
     |> assign(:anomaly_capacity_detail, nil)
     |> assign(:selected_anomaly_capacity_detail, nil)
     |> assign(:anomaly_capacity_detail_metric_sections, [])
     |> assign(
       :metric_sections,
       SysmonMetrics.annotate_metric_sections(
         Map.get(socket.assigns, :metric_sections),
         Map.get(socket.assigns, :anomaly_capacity)
       )
     )}
  end

  def handle_event("view_mtr_trace", %{"id" => trace_id}, socket) do
    opts = [time: listed_mtr_trace_time(socket.assigns, trace_id)]

    case MtrRuntime.get_trace_detail(socket.assigns.current_scope, trace_id, opts) do
      {:ok, trace, hops} ->
        {:noreply,
         socket
         |> assign(:selected_mtr_trace, trace)
         |> assign(:selected_mtr_hops, hops)
         |> assign(:show_mtr_trace_modal, true)}

      {:error, :not_found} ->
        {:noreply, put_flash(socket, :error, "MTR trace not found")}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Failed to load MTR trace details")}
    end
  end

  def handle_event("close_mtr_trace_modal", _params, socket) do
    {:noreply,
     socket
     |> assign(:show_mtr_trace_modal, false)
     |> assign(:selected_mtr_trace, nil)
     |> assign(:selected_mtr_hops, [])}
  end

  # ---------------------------------------------------------------------------
  # Interface Selection Events
  # ---------------------------------------------------------------------------

  def handle_event("toggle_interface_select", %{"uid" => uid}, socket) do
    {:noreply, InterfaceRuntime.toggle_select(socket, uid)}
  end

  def handle_event("toggle_select_all_interfaces", _params, socket) do
    {:noreply, InterfaceRuntime.toggle_select_all(socket)}
  end

  def handle_event("clear_interface_selection", _params, socket) do
    {:noreply, InterfaceRuntime.clear_selection(socket)}
  end

  def handle_event("run_action_for_interface_selection", _params, socket) do
    {:noreply, InterfaceRuntime.run_action_for_selection(socket)}
  end

  def handle_event("close_northbound_interface_action_modal", _params, socket) do
    {:noreply, NorthboundInterfaceRuntime.close_modal(socket)}
  end

  def handle_event("northbound_interface_action_change", %{"action" => params}, socket) do
    {:noreply, NorthboundInterfaceRuntime.change_action(socket, params)}
  end

  def handle_event("launch_northbound_interface_action", %{"action" => params}, socket) do
    {:noreply, NorthboundInterfaceRuntime.launch(socket, params)}
  end

  def handle_event("open_interfaces_bulk_edit", _params, socket) do
    {:noreply, InterfaceRuntime.open_bulk_edit(socket)}
  end

  def handle_event("close_interfaces_bulk_edit", _params, socket) do
    {:noreply, InterfaceRuntime.close_bulk_edit(socket)}
  end

  def handle_event("apply_interfaces_bulk_edit", %{"bulk" => params}, socket) do
    {:noreply, InterfaceRuntime.apply_bulk_edit(socket, params, srql_module())}
  end

  def handle_event("toggle_interface_favorite", %{"uid" => uid}, socket) do
    {:noreply, InterfaceRuntime.toggle_favorite(socket, uid, srql_module())}
  end

  def handle_event("toggle_interface_metrics", %{"uid" => uid}, socket) do
    {:noreply, InterfaceRuntime.toggle_metrics(socket, uid, srql_module())}
  end

  def handle_event("enable_favorited_interface_metrics", _params, socket) do
    {:noreply, InterfaceRuntime.enable_favorited_metrics(socket, srql_module())}
  end

  @allowed_flow_filter_fields ~w(
    src_endpoint_ip dst_endpoint_ip dst_endpoint_port protocol_name
    protocol_group protocol_num proto direction_label dst_service_label app sampler_address
    src_port dst_port
  )

  # Not `value`: the browser overwrites that key with the button's own (empty) value.
  def handle_event("topn_filter", %{"field" => field, "filter" => value}, socket)
      when field in @allowed_flow_filter_fields do
    {:noreply,
     FlowRuntime.apply_topn_filter(
       socket,
       %{"field" => field, "value" => value},
       srql_module(),
       @flows_limit
     )}
  end

  def handle_event("topn_filter", _params, socket), do: {:noreply, socket}

  def handle_event("clear_topn_filter", _params, socket) do
    {:noreply, FlowRuntime.clear_topn_filter(socket, srql_module(), @flows_limit)}
  end

  def handle_event("facet_toggle", %{"field" => field, "filter" => value}, socket)
      when field in @allowed_flow_filter_fields do
    {:noreply,
     FlowRuntime.toggle_facet(
       socket,
       %{"field" => field, "value" => value},
       srql_module(),
       @flows_limit
     )}
  end

  def handle_event("facet_toggle", _params, socket), do: {:noreply, socket}

  def handle_event("facet_clear", _params, socket) do
    {:noreply, FlowRuntime.clear_facets(socket, srql_module(), @flows_limit)}
  end

  def handle_event("chart_zoom", params, socket) do
    {:noreply, FlowRuntime.apply_chart_zoom(socket, params, srql_module(), @flows_limit)}
  end

  def handle_event("clear_zoom", _params, socket) do
    {:noreply, FlowRuntime.clear_zoom(socket, srql_module(), @flows_limit)}
  end

  def handle_event("test_gnmi_capabilities", params, socket) do
    scope = socket.assigns.current_scope

    if can_probe_gnmi?(scope) do
      device_uid = socket.assigns.device_uid
      device_row = socket.assigns.device_row || %{}
      gnmi_context = socket.assigns.gnmi_context || %{}

      assignment = gnmi_context[:assignment]
      candidate = gnmi_context[:candidate]

      port =
        parse_optional_port(params["port"]) ||
          candidate_port(candidate) ||
          6030

      endpoint =
        non_blank_str(params["endpoint"]) ||
          (assignment && non_blank_str(Map.get(assignment, :endpoint))) ||
          format_probe_endpoint(
            non_blank_str(params["target"]) || get_device_ip([device_row]),
            port
          )

      pool_id =
        non_blank_str(params["pool_id"]) ||
          (assignment && non_blank_str(Map.get(assignment, :pool_id)))

      server_name =
        non_blank_str(params["server_name"]) ||
          (assignment && non_blank_str(Map.get(assignment, :server_name)))

      credential_grant_id =
        non_blank_str(params["credential_grant_id"]) ||
          (assignment && Map.get(assignment, :credential_grant_id) &&
             to_string(Map.get(assignment, :credential_grant_id)))

      probe_params =
        %{
          "device_uid" => device_uid,
          "endpoint" => endpoint,
          "pool_id" => pool_id,
          "server_name" => server_name,
          "credential_grant_id" => credential_grant_id
        }
        |> Enum.reject(fn {_k, v} -> is_nil(v) or v == "" end)
        |> Map.new()

      request_ref = make_ref()

      {:noreply,
       socket
       |> assign(:gnmi_probe_loading, true)
       |> assign(:gnmi_probe_error, nil)
       |> assign(:gnmi_probe_request_ref, request_ref)
       |> start_async({:gnmi_capabilities_probe, device_uid, request_ref}, fn ->
         gnmi_service().probe_capabilities(scope, probe_params)
       end)}
    else
      {:noreply,
       assign(
         socket,
         :gnmi_probe_error,
         "Permission denied: requires settings.networks.manage, scans.execute, or devices.update"
       )}
    end
  end

  def handle_event("toggle_gnmi_editor", _params, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "settings.networks.manage") do
      opening? = not Map.get(socket.assigns, :gnmi_editor_open, false)

      socket =
        if opening? do
          ctx = socket.assigns.gnmi_context || %{}
          params = gnmi_override_form_params(ctx)

          socket
          |> assign(:gnmi_editor_open, true)
          |> assign(:gnmi_override_form, to_form(params, as: :gnmi_override))
          |> assign(:gnmi_credentials, gnmi_service().list_gnmi_credentials(scope))
          |> assign(:gnmi_rules, gnmi_service().list_gnmi_rules(scope))
          |> assign(:gnmi_known_pools, gnmi_service().known_pools(scope))
        else
          assign(socket, :gnmi_editor_open, false)
        end

      {:noreply, socket}
    else
      {:noreply, put_flash(socket, :error, "Permission denied: requires settings.networks.manage")}
    end
  end

  def handle_event("validate_gnmi_override", %{"gnmi_override" => params}, socket) do
    {:noreply, assign(socket, :gnmi_override_form, to_form(params, as: :gnmi_override))}
  end

  def handle_event("add_gnmi_suggestion", %{"id" => suggestion_id}, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "settings.networks.manage") do
      ctx = socket.assigns.gnmi_context || %{}
      suggestions = List.wrap(ctx[:capability_suggestions])

      case Enum.find(suggestions, &(&1.id == suggestion_id)) do
        nil ->
          {:noreply, socket}

        suggestion ->
          current_params =
            case socket.assigns[:gnmi_override_form] do
              %Phoenix.HTML.Form{source: %{} = src} -> src
              _ -> gnmi_override_form_params(ctx)
            end

          subs =
            merge_json_array(
              current_params["extra_subscriptions_json"],
              suggestion.subscriptions,
              &{&1["path"], &1["mode"]}
            )

          mappings =
            merge_json_array(
              current_params["extra_metric_mappings_json"],
              suggestion.metric_mappings,
              & &1["gnmi_path_pattern"]
            )

          updated_params =
            current_params
            |> Map.put("extra_subscriptions_json", Jason.encode!(subs, pretty: true))
            |> Map.put("extra_metric_mappings_json", Jason.encode!(mappings, pretty: true))

          {:noreply,
           socket
           |> assign(:gnmi_override_form, to_form(updated_params, as: :gnmi_override))
           |> put_flash(:info, "Added #{suggestion.label} quick-pick. Review and click Save & Sync.")}
      end
    else
      {:noreply, put_flash(socket, :error, "Permission denied: requires settings.networks.manage")}
    end
  end

  def handle_event("save_gnmi_override", %{"gnmi_override" => params}, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "settings.networks.manage") do
      with {:ok, extra_subs} <- decode_gnmi_json_array(params["extra_subscriptions_json"], "extra subscriptions"),
           {:ok, extra_mappings} <- decode_gnmi_json_array(params["extra_metric_mappings_json"], "extra metric mappings"),
           attrs =
             params
             |> Map.drop(["extra_subscriptions_json", "extra_metric_mappings_json"])
             |> Map.put("extra_subscriptions", extra_subs)
             |> Map.put("extra_metric_mappings", extra_mappings),
           {:ok, _view} <-
             device_gnmi_service().upsert_override(scope, socket.assigns.device_uid, attrs) do
        {:noreply,
         socket
         |> assign(:gnmi_editor_open, false)
         |> reload_gnmi_context()
         |> put_flash(:info, "gNMI device settings saved and synced")}
      else
        {:error, reason} ->
          {:noreply, put_flash(socket, :error, format_gnmi_override_error(reason))}
      end
    else
      {:noreply, put_flash(socket, :error, "Permission denied: requires settings.networks.manage")}
    end
  end

  def handle_event("toggle_gnmi_pause", _params, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "settings.networks.manage") do
      override = get_in(socket.assigns.gnmi_context || %{}, [:override])
      currently_paused? = not is_nil(override) and Map.get(override, :enabled, true) == false
      next_enabled = currently_paused?

      case device_gnmi_service().upsert_override(scope, socket.assigns.device_uid, %{
             "enabled" => next_enabled
           }) do
        {:ok, _view} ->
          {:noreply,
           socket
           |> reload_gnmi_context()
           |> put_flash(
             :info,
             if(next_enabled, do: "gNMI collection resumed", else: "gNMI collection paused")
           )}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, format_gnmi_override_error(reason))}
      end
    else
      {:noreply, put_flash(socket, :error, "Permission denied: requires settings.networks.manage")}
    end
  end

  def handle_event("delete_gnmi_override", _params, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "settings.networks.manage") do
      case device_gnmi_service().delete_override(scope, socket.assigns.device_uid) do
        {:ok, view} ->
          msg =
            if view.matched_profile,
              do: "Reverted to fleet profile #{view.matched_profile.name}",
              else: "Standalone gNMI override removed"

          {:noreply,
           socket
           |> assign(:gnmi_editor_open, false)
           |> reload_gnmi_context()
           |> put_flash(:info, msg)}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, format_gnmi_override_error(reason))}
      end
    else
      {:noreply, put_flash(socket, :error, "Permission denied: requires settings.networks.manage")}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp reload_gnmi_context(socket) do
    ctx =
      InterfaceData.load_gnmi_context(
        socket.assigns.current_scope,
        socket.assigns.device_uid,
        socket.assigns[:device_row]
      )

    settings =
      InterfaceData.load_interface_settings(
        socket.assigns.current_scope,
        socket.assigns.device_uid
      )

    interfaces = InterfaceData.apply_interface_settings(socket.assigns.network_interfaces, settings.by_uid)

    socket
    |> assign(:gnmi_context, ctx)
    |> assign(:network_interfaces, interfaces)
  end

  defp gnmi_override_form_params(ctx) do
    override = ctx[:override]
    profile = ctx[:matched_profile]
    candidate = ctx[:candidate]
    assignment = ctx[:assignment]

    %{
      "enabled" => if(override, do: override.enabled != false, else: true),
      "pool_id" =>
        (override && override.pool_id) ||
          (assignment && assignment.pool_id) ||
          if(is_nil(profile), do: "pool-core-01", else: ""),
      "port" =>
        (override && override.port) ||
          (is_nil(profile) && candidate && candidate["port"]) ||
          "",
      "connection_mode" => (override && override.connection_mode && to_string(override.connection_mode)) || "",
      "tls_mode" => (override && override.tls_mode && to_string(override.tls_mode)) || "",
      "preset" => (override && override.preset && to_string(override.preset)) || "",
      "sample_interval_seconds" => (override && override.sample_interval_seconds) || "",
      "heartbeat_interval_seconds" => (override && override.heartbeat_interval_seconds) || "",
      "interface_scope_mode" =>
        (override && override.interface_scope_mode && to_string(override.interface_scope_mode)) || "all",
      "credential_secret_id" => (override && override.credential_secret_id) || "",
      "credential_rule_id" => (override && override.credential_rule_id) || "",
      "extra_subscriptions_json" => Jason.encode!((override && override.extra_subscriptions) || [], pretty: true),
      "extra_metric_mappings_json" => Jason.encode!((override && override.extra_metric_mappings) || [], pretty: true)
    }
  end

  defp merge_json_array(raw_json, additions, key_fn) do
    existing =
      case Jason.decode(to_string(raw_json || "[]")) do
        {:ok, list} when is_list(list) -> list
        _ -> []
      end

    existing_keys = MapSet.new(existing, key_fn)

    new_items =
      Enum.reject(additions, fn item ->
        MapSet.member?(existing_keys, key_fn.(item))
      end)

    existing ++ new_items
  end

  defp decode_gnmi_json_array(nil, _label), do: {:ok, []}
  defp decode_gnmi_json_array("", _label), do: {:ok, []}

  defp decode_gnmi_json_array(raw, label) when is_binary(raw) do
    case Jason.decode(raw) do
      {:ok, list} when is_list(list) ->
        if Enum.all?(list, &is_map/1),
          do: {:ok, list},
          else: {:error, {:invalid_request, "#{label} must contain JSON objects"}}

      _ ->
        {:error, {:invalid_request, "invalid JSON array in #{label}"}}
    end
  end

  defp format_gnmi_override_error({:invalid_request, message}), do: message

  defp format_gnmi_override_error(:raw_credentials_not_allowed),
    do: "Raw credentials are not allowed; select a credential secret or rule reference."

  defp format_gnmi_override_error(:forbidden), do: "Permission denied: requires settings.networks.manage"

  defp format_gnmi_override_error(%Ash.Error.Invalid{errors: errors}),
    do: Enum.map_join(errors, "; ", &Map.get(&1, :message, inspect(&1)))

  defp format_gnmi_override_error(reason), do: "Failed to save gNMI settings: #{inspect(reason)}"

  defp device_gnmi_service do
    Application.get_env(:serviceradar_web_ng, :device_gnmi_service, DeviceCollection)
  end

  defp can_probe_gnmi?(scope) do
    RBAC.can?(scope, "settings.networks.manage") or
      RBAC.can?(scope, "scans.execute") or
      RBAC.can?(scope, "devices.update")
  end

  defp parse_optional_port(nil), do: nil
  defp parse_optional_port(""), do: nil
  defp parse_optional_port(value) when is_integer(value) and value > 0, do: value

  defp parse_optional_port(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {port, ""} when port > 0 and port <= 65_535 -> port
      _ -> nil
    end
  end

  defp parse_optional_port(_), do: nil

  defp candidate_port(%{} = candidate) do
    parse_optional_port(candidate["port"] || candidate[:port])
  end

  defp candidate_port(_), do: nil

  defp format_probe_endpoint(nil, _port), do: nil

  defp format_probe_endpoint(host, port) when is_binary(host) do
    if String.contains?(host, ":") and not String.starts_with?(host, "[") do
      "[#{host}]:#{port}"
    else
      "#{host}:#{port}"
    end
  end

  defp non_blank_str(val) when is_binary(val) do
    case String.trim(val) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp non_blank_str(_), do: nil

  defp gnmi_service do
    Application.get_env(:serviceradar_web_ng, :gnmi_service, ServiceRadarWebNG.Gnmi)
  end

  defp format_gnmi_probe_error(:forbidden), do: "Permission denied for gNMI capability probe."

  defp format_gnmi_probe_error(:raw_credentials_not_allowed),
    do: "Raw credentials are not accepted; bind a saved credential."

  defp format_gnmi_probe_error(reason) when is_binary(reason), do: reason
  defp format_gnmi_probe_error(reason) when is_atom(reason), do: "Probe failed: #{reason}"
  defp format_gnmi_probe_error(reason), do: "Probe failed: #{inspect(reason)}"

  defp anomaly_capacity_detail_rows(%{anomaly_rows: rows}, "anomaly"), do: rows
  defp anomaly_capacity_detail_rows(%{anomaly_rows: rows}, "capacity_notice"), do: rows
  defp anomaly_capacity_detail_rows(%{capacity_rows: rows}, "capacity"), do: rows
  defp anomaly_capacity_detail_rows(_overview, _kind), do: nil

  defp reload_anomaly_capacity_page(socket, cursor, page_delta) when is_binary(cursor) and cursor != "" do
    identity = Map.get(socket.assigns.anomaly_capacity || %{}, :identity)

    data =
      AnomalyCapacityData.load(
        srql_module(),
        identity,
        socket.assigns.current_scope,
        anomaly_load_opts(Map.get(socket.assigns, :anomaly_capacity_filters, %{}),
          anomaly_cursor: cursor
        )
      )

    page =
      socket.assigns
      |> Map.get(:anomaly_capacity_page, 1)
      |> Kernel.+(page_delta)
      |> max(1)

    socket
    |> assign(:anomaly_capacity, data)
    |> assign(:anomaly_capacity_page, page)
    |> assign(:anomaly_capacity_detail, nil)
    |> assign(:selected_anomaly_capacity_detail, nil)
    |> assign(:anomaly_capacity_detail_metric_sections, [])
    |> assign(
      :metric_sections,
      SysmonMetrics.annotate_metric_sections(Map.get(socket.assigns, :metric_sections), data)
    )
  end

  defp reload_anomaly_capacity_page(socket, _cursor, _page_delta), do: socket

  defp reload_anomaly_capacity_first_page(socket, filters) do
    identity = Map.get(socket.assigns.anomaly_capacity || %{}, :identity)

    data =
      AnomalyCapacityData.load(
        srql_module(),
        identity,
        socket.assigns.current_scope,
        anomaly_load_opts(filters)
      )

    socket
    |> assign(:anomaly_capacity, data)
    |> assign(:anomaly_capacity_filters, filters)
    |> assign(:anomaly_capacity_page, 1)
    |> assign(:anomaly_capacity_detail, nil)
    |> assign(:selected_anomaly_capacity_detail, nil)
    |> assign(:anomaly_capacity_detail_metric_sections, [])
    |> assign(
      :metric_sections,
      SysmonMetrics.annotate_metric_sections(Map.get(socket.assigns, :metric_sections), data)
    )
  end

  defp normalize_anomaly_filters(filters) when is_map(filters) do
    %{
      "severity" =>
        normalize_anomaly_filter_value(
          Map.get(filters, "severity"),
          ~w(all critical high medium low),
          "all"
        ),
      "status" =>
        normalize_anomaly_filter_value(
          Map.get(filters, "status"),
          ~w(all open pending cleared),
          "all"
        ),
      "sort" =>
        normalize_anomaly_filter_value(
          Map.get(filters, "sort"),
          ~w(newest oldest severity),
          "newest"
        )
    }
  end

  defp normalize_anomaly_filters(_filters), do: %{"severity" => "all", "status" => "all", "sort" => "newest"}

  defp normalize_anomaly_filter_value(value, allowed, default) when is_binary(value) do
    value = String.trim(value)
    if value in allowed, do: value, else: default
  end

  defp normalize_anomaly_filter_value(_value, _allowed, default), do: default

  defp anomaly_load_opts(filters, extra \\ []) do
    filters = normalize_anomaly_filters(filters)

    Keyword.merge(
      [
        anomaly_severity: empty_filter_to_nil(Map.get(filters, "severity")),
        anomaly_status: empty_filter_to_nil(Map.get(filters, "status")),
        anomaly_sort: Map.get(filters, "sort", "newest")
      ],
      extra
    )
  end

  defp empty_filter_to_nil(value) when value in [nil, "", "all"], do: nil
  defp empty_filter_to_nil(value), do: value

  # A long episode can exceed the point limit before the chart reaches recovery.
  # Keep the two observation windows bounded independently of the duration.
  defp load_anomaly_capacity_detail_metric_sections(socket, detail) do
    latest = detail_sections(socket, detail)

    case opening_detail(detail) do
      nil ->
        latest

      opening ->
        opening = put_in(opening, [:row, "chart_opening"], true)

        first =
          socket
          |> detail_sections(opening)
          |> Enum.map(&Map.merge(&1, %{opening_detail: opening, subtitle: "episode opening"}))

        first ++ latest
    end
  end

  defp opening_detail(%{kind: "anomaly", row: row} = detail) do
    with nil <- row["metric_context_time"],
         %DateTime{} = opened <- parse_detail_datetime(row["window_started_at"]),
         %DateTime{} = latest <- detail_center_time(row),
         true <- DateTime.diff(latest, opened) > @detail_half_window_seconds do
      opening = Enum.find(Map.get(detail, :transitions, []), &(&1.transition == "open"))
      fields = ~w(source_identity metric_name metric_class if_index series_key interface_uid detector window_started_at)
      evidence = if opening, do: opening.evidence || %{}, else: %{}
      row = evidence |> Map.merge(Map.take(row, fields)) |> Map.put("time", DateTime.to_iso8601(opened))
      %{kind: "anomaly", row: row}
    else
      _ -> nil
    end
  end

  defp opening_detail(_), do: nil

  defp detail_sections(socket, %{kind: "capacity", row: %{"metric_class" => class} = row})
       when class in ["disk", "cpu", "memory"] do
    AnomalyCapacityData.forecast_history(srql_module(), row, socket.assigns.current_scope)
  end

  defp detail_sections(socket, %{
         row: %{"source_identity" => %{"metric_class" => "sysmon." <> _ = class, "tags" => tags}} = row
       })
       when is_map(tags) do
    ctx = %{
      device_uid: socket.assigns.device_uid,
      metric_name: row["metric_name"],
      metric_class: class,
      tags: tags,
      if_index: row["if_index"],
      snmp?: false,
      interface_label: tags["interface"]
    }

    with range when is_binary(range) <- detail_time_range(row),
         {:ok, [panel]} <- AnomalyMetricQueries.load(srql_module(), ctx, range, socket.assigns.current_scope) do
      [
        %{
          key: "host-measurement",
          title: panel.title,
          subtitle: detail_window_label(row),
          subtitle_time: detail_center_time(row),
          panels: [Map.put(panel, :id, "measurement")]
        }
      ]
    else
      _ -> []
    end
  end

  defp detail_sections(socket, %{row: %{} = row} = detail) do
    if interface_or_snmp_finding?(row) do
      load_anomaly_capacity_detail_interface_sections(socket, row)
    else
      load_anomaly_capacity_detail_sysmon_sections(socket, row, detail)
    end
  end

  defp load_anomaly_capacity_detail_sysmon_sections(socket, row, detail) do
    with identity when is_map(identity) <-
           Map.get(socket.assigns.anomaly_capacity || %{}, :identity),
         time_range when is_binary(time_range) <- detail_time_range(row),
         sysmon_filters =
           SysmonMetrics.resolve_sysmon_filter_tokens(
             srql_module(),
             identity,
             socket.assigns.current_scope
           ),
         true <- sysmon_filters != [] do
      srql_module()
      |> SysmonMetrics.load_metric_sections(sysmon_filters, socket.assigns.current_scope,
        time_range: time_range,
        bucket: @detail_metric_bucket,
        window_label: detail_window_label(row),
        metrics_limit: 500,
        cpu_metrics_limit: 20_000,
        disk_metrics_limit: 500
      )
      |> SysmonMetrics.annotate_metric_sections(
        socket.assigns.anomaly_capacity,
        selected_anomaly_row(detail)
      )
      |> put_detail_section_subtitle_time(row)
    else
      _ -> []
    end
  end

  defp load_anomaly_capacity_detail_interface_sections(socket, row) do
    with device_uid when is_binary(device_uid) <- Map.get(socket.assigns, :device_uid),
         time_range when is_binary(time_range) <- detail_time_range(row),
         {:ok, panels} <-
           InterfaceData.load_interface_metric_section(
             srql_module(),
             device_uid,
             row,
             socket.assigns.network_interfaces,
             socket.assigns.current_scope,
             time_range: time_range,
             bucket: @detail_metric_bucket
           ) do
      [
        %{
          key: "interfaces",
          title: "Interface metrics",
          subtitle: detail_window_label(row),
          subtitle_time: detail_center_time(row),
          error: nil,
          panels: panels
        }
      ]
    else
      _ -> []
    end
  end

  defp interface_or_snmp_finding?(row) do
    text =
      [
        Map.get(row, "metric_class"),
        Map.get(row, "metric_name"),
        Map.get(row, "finding_title"),
        Map.get(row, "reason")
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.map_join(" ", &to_string/1)
      |> String.downcase()

    String.contains?(text, "snmp") or String.contains?(text, "interface") or
      String.contains?(text, "if_")
  end

  defp detail_time_range(row) do
    with %DateTime{} = center <- detail_center_time(row) do
      start_dt = DateTime.shift(center, second: -@detail_half_window_seconds)
      end_dt = DateTime.shift(center, second: @detail_half_window_seconds)
      "[#{DateTime.to_iso8601(start_dt)},#{DateTime.to_iso8601(end_dt)}]"
    end
  end

  defp detail_window_label(_row), do: "selected finding window"

  defp put_detail_section_subtitle_time(sections, row) when is_list(sections) do
    case detail_center_time(row) do
      %DateTime{} = center ->
        Enum.map(sections, fn
          section when is_map(section) -> Map.put(section, :subtitle_time, center)
          section -> section
        end)

      _ ->
        sections
    end
  end

  defp put_detail_section_subtitle_time(sections, _row), do: sections

  defp detail_center_time(row) do
    row
    |> first_present_detail_time([
      "metric_context_time",
      "time",
      "timestamp",
      "forecasted_at",
      "window_ended_at"
    ])
    |> parse_detail_datetime()
  end

  defp first_present_detail_time(row, keys) do
    Enum.find_value(keys, fn key ->
      case Map.get(row, key) do
        value when is_binary(value) and value != "" -> value
        %DateTime{} = value -> value
        %NaiveDateTime{} = value -> value
        _ -> nil
      end
    end)
  end

  defp parse_detail_datetime(%DateTime{} = dt), do: dt
  defp parse_detail_datetime(%NaiveDateTime{} = ndt), do: DateTime.from_naive!(ndt, "Etc/UTC")

  defp parse_detail_datetime(value) when is_binary(value) do
    value = String.trim(value)

    if value == "" do
      nil
    else
      case DateTime.from_iso8601(value) do
        {:ok, dt, _offset} -> dt
        _ -> nil
      end
    end
  end

  defp parse_detail_datetime(_value), do: nil

  @impl true
  def render(assigns), do: ServiceRadarWebNGWeb.DeviceLive.ShowTemplate.render(assigns)

  defp drop_low_value_categories(panels) when is_list(panels) do
    Enum.reject(panels, &low_value_categories_panel?/1)
  end

  defp drop_table_panels(panels) when is_list(panels) do
    Enum.reject(panels, &(&1.plugin == TablePlugin))
  end

  defp low_value_categories_panel?(%{plugin: CategoriesPlugin, assigns: assigns}) do
    case Map.get(assigns, :viz) do
      {:categories, %{label: label, value: value}} ->
        normalize_viz_key(label) == "modified" and normalize_viz_key(value) == "type_id"

      _ ->
        false
    end
  end

  defp low_value_categories_panel?(_), do: false

  defp normalize_viz_key(value) do
    value
    |> to_string()
    |> String.trim()
    |> String.downcase()
  end

  # ---------------------------------------------------------------------------
  # Data Loading Functions
  # ---------------------------------------------------------------------------

  defp srql_module do
    Application.get_env(:serviceradar_web_ng, :srql_module, ServiceRadarWebNG.SRQL)
  end

  defp devices_return_path(params, socket) do
    case Map.get(params, "return_to") do
      value when is_binary(value) -> IndexPath.sanitize(value)
      _ -> socket.assigns[:devices_return_path] || "/devices"
    end
  end

  defp get_device_ip(results) do
    case List.first(Enum.filter(results, &is_map/1)) do
      nil -> nil
      row -> Map.get(row, "ip")
    end
  end

  # The listed row's time lets the trace lookup skip every other chunk.
  defp listed_mtr_trace_time(assigns, trace_id) do
    [Map.get(assigns, :mtr_traces, []), Map.get(assigns, :mtr_recent_traces, [])]
    |> Enum.concat()
    |> Enum.find_value(fn
      %{"id" => ^trace_id, "time" => %DateTime{} = time} -> time
      _ -> nil
    end)
  end

  defp single_device_filter?(query) do
    query
    |> SRQLBuilder.tokenize()
    |> Enum.any?(fn token ->
      trimmed = String.trim_leading(token, "!")
      String.starts_with?(trimmed, "uid:") or String.starts_with?(trimmed, "device_id:")
    end)
  end
end
