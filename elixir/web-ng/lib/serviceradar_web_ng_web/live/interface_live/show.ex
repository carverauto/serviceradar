defmodule ServiceRadarWebNGWeb.InterfaceLive.Show do
  @moduledoc """
  LiveView for displaying detailed interface information.
  """
  use ServiceRadarWebNGWeb, :live_view

  import ServiceRadarWebNGWeb.InterfaceLive.Show.Data
  import ServiceRadarWebNGWeb.InterfaceLive.Show.Presentation
  import ServiceRadarWebNGWeb.InterfaceLive.Show.Settings

  alias ServiceRadar.Automation.Northbound.History, as: NorthboundHistory
  alias ServiceRadar.Inventory.InterfaceSettings
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.InterfaceLive.MetricsQuery
  alias ServiceRadarWebNGWeb.InterfaceLive.MetricThresholdForm
  alias ServiceRadarWebNGWeb.InterfaceLive.SettingsAuth
  alias ServiceRadarWebNGWeb.InterfaceLive.Show.Edits
  alias ServiceRadarWebNGWeb.InterfaceLive.Show.Page
  alias ServiceRadarWebNGWeb.SRQL.Page, as: SRQLPage

  require Logger

  @interface_entities ~w(interfaces interface discovered_interfaces)

  @settings_edits ~w(toggle_metric toggle_gnmi_counter toggle_gnmi_interface_enabled toggle_favorite save_egress_settings save_metric_settings save_group delete_group)
  @edit_modals ~w(open_metric_modal open_group_modal)
  @settings_unread "Interface settings could not be loaded. Reload the page to change them."
  @gnmi_live_refresh_ms 10_000
  @valid_time_ranges ~w(last_15m last_1h last_6h last_24h)

  @impl true
  def mount(_params, _session, socket) do
    srql = %{
      enabled: true,
      entity: "interfaces",
      page_path: nil,
      query: nil,
      draft: nil,
      error: nil,
      viz: nil,
      loading: false,
      builder_available: false,
      builder_open: false,
      builder_supported: false,
      builder_sync: false,
      builder: %{}
    }

    {:ok,
     socket
     |> assign(:page_title, "Interface Details")
     |> assign(:interface, nil)
     |> assign(:metric_source, :snmp)
     |> assign(:available_metrics, [])
     |> assign(:device, nil)
     |> assign(:settings, nil)
     |> assign(:settings_unread?, false)
     |> assign(:srql, srql)
     |> assign(:metric_form, to_form(%{}, as: :metric))
     |> assign(:egress_form, to_form(egress_form_values(nil), as: :egress))
     |> assign(:can_update_devices, false)
     |> assign(:settings_access_revoked, false)
     |> assign(:metric_modal_open, false)
     |> assign(:metric_modal_metric, nil)
     |> assign(:group_modal_open, false)
     |> assign(:group_modal_group, nil)
     |> assign(:group_form, to_form(%{}, as: :group))
     |> assign(:northbound_history, [])
     |> assign(:northbound_history_error, nil)
     |> assign(:can_view_northbound_history, false)
     |> assign(:loading, true)
     |> assign(:error, nil)
     |> assign(:metrics_time_range, nil)
     |> assign(:gnmi_interface_scope_mode, :all)
     |> assign(:gnmi_refresh_timer, nil)
     |> assign(:metrics_request_ref, nil)
     |> assign(:metrics_loading, false)
     |> assign(:metrics, %{panels: [], error: nil, message: nil})}
  end

  @impl true
  def handle_params(%{"device_uid" => device_uid, "interface_uid" => interface_uid} = params, uri, socket) do
    scope = socket.assigns.current_scope
    srql_module = Application.get_env(:serviceradar_web_ng, :srql_module, ServiceRadarWebNG.SRQL)
    connected? = connected?(socket)

    # Load interface data (skip StarRocks gNMI enrichment on disconnected render for non-gNMI UIDs)
    {interface, error} = load_interface(srql_module, device_uid, interface_uid, scope, enrich_gnmi: connected?)

    # Load device data for breadcrumb
    {device, _device_error} = load_device(srql_module, device_uid, scope)

    # Load interface settings (favorites, metrics enabled)
    {settings, settings_unread?} =
      case InterfaceSettings.get_by_interface(device_uid, interface_uid, scope: scope, not_found_error?: false) do
        {:ok, settings} -> {settings, false}
        {:error, _reason} -> {nil, true}
      end

    socket = if settings_unread?, do: put_flash(socket, :error, @settings_unread), else: socket

    metric_source = MetricsQuery.source(interface)

    same_interface? =
      socket.assigns[:device_uid] == device_uid and
        socket.assigns[:interface_uid] == interface_uid

    time_range =
      (same_interface? && socket.assigns[:metrics_time_range]) ||
        if(metric_source == :gnmi, do: "last_1h", else: "last_24h")

    metrics =
      if same_interface? and connected? and not is_nil(interface) do
        socket.assigns[:metrics] || %{panels: [], error: nil, message: nil}
      else
        %{panels: [], error: nil, message: nil}
      end

    can_view_northbound_history = RBAC.can?(scope, "northbound.actions.view")
    can_update_devices = RBAC.can?(scope, "devices.update")

    {northbound_history, northbound_history_error} =
      load_northbound_interface_history(
        scope,
        device_uid,
        interface_uid,
        can_view_northbound_history
      )

    page_title =
      if interface do
        interface_name(interface)
      else
        "Interface Details"
      end

    default_query =
      "in:interfaces device_id:\"#{escape_value(device_uid)}\" " <>
        "interface_uid:\"#{escape_value(interface_uid)}\" latest:true limit:1"

    query =
      params
      |> Map.get("q", default_query)
      |> to_string()
      |> String.trim()
      |> case do
        "" -> default_query
        other -> other
      end

    page_path =
      uri
      |> to_string()
      |> URI.parse()
      |> Map.get(:path)

    srql =
      socket.assigns.srql
      |> Map.put(:query, query)
      |> Map.put(:draft, query)
      |> Map.put(:error, nil)
      |> Map.put(:loading, false)
      |> Map.put(:page_path, page_path)

    gnmi_scope_mode =
      if metric_source == :gnmi do
        ServiceRadarWebNG.Gnmi.DeviceCollection.load_device_context(scope, device_uid).interface_scope_mode
      else
        :all
      end

    socket =
      socket
      |> cancel_gnmi_refresh()
      |> cancel_interface_metrics_load()
      |> assign(:device_uid, device_uid)
      |> assign(:interface_uid, interface_uid)
      |> assign(:interface, interface)
      |> assign(:metric_source, metric_source)
      |> assign(:gnmi_interface_scope_mode, gnmi_scope_mode)
      |> assign(:metrics_time_range, time_range)
      |> assign(:available_metrics, MetricsQuery.available_metrics(interface || %{}, metric_source))
      |> assign(:device, device)
      |> assign(:settings, settings)
      |> assign(:settings_unread?, settings_unread?)
      |> assign(:egress_form, to_form(egress_form_values(settings), as: :egress))
      |> assign(:can_update_devices, can_update_devices)
      |> assign(:srql, srql)
      |> assign(:loading, false)
      |> assign(:error, error)
      |> assign(:metrics, metrics)
      |> assign(:northbound_history, northbound_history)
      |> assign(:northbound_history_error, northbound_history_error)
      |> assign(:can_view_northbound_history, can_view_northbound_history)
      |> assign(:page_title, page_title)

    socket =
      if connected? and not is_nil(interface) do
        start_interface_metrics_load(socket)
      else
        assign(socket, :metrics_loading, false)
      end

    {:noreply, socket}
  end

  @impl true
  def handle_info({:refresh_gnmi_interface_metrics, device_uid, interface_uid}, socket) do
    socket = assign(socket, :gnmi_refresh_timer, nil)

    if connected?(socket) and
         socket.assigns[:metric_source] == :gnmi and
         MetricsQuery.enabled?(socket.assigns[:settings], :gnmi) and
         socket.assigns[:device_uid] == device_uid and
         socket.assigns[:interface_uid] == interface_uid and
         is_nil(socket.assigns[:metrics_request_ref]) do
      {:noreply, start_interface_metrics_load(socket)}
    else
      {:noreply, socket}
    end
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  @impl true
  def handle_async({:interface_metrics, device_uid, interface_uid, request_ref}, {:ok, metrics}, socket) do
    if socket.assigns[:device_uid] == device_uid and
         socket.assigns[:interface_uid] == interface_uid and
         socket.assigns[:metrics_request_ref] == request_ref do
      {:noreply,
       socket
       |> assign(:metrics_request_ref, nil)
       |> assign(:metrics_loading, false)
       |> assign(:metrics, metrics)
       |> schedule_gnmi_refresh()}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:interface_metrics, device_uid, interface_uid, request_ref}, {:exit, reason}, socket) do
    if socket.assigns[:device_uid] == device_uid and
         socket.assigns[:interface_uid] == interface_uid and
         socket.assigns[:metrics_request_ref] == request_ref do
      Logger.warning("Interface metrics async load failed",
        device_uid: device_uid,
        reason: inspect(reason)
      )

      metrics =
        case socket.assigns[:metrics] do
          %{panels: [], error: nil} ->
            %{panels: [], error: "Could not load interface metrics.", message: nil}

          existing ->
            existing
        end

      {:noreply,
       socket
       |> assign(:metrics_request_ref, nil)
       |> assign(:metrics_loading, false)
       |> assign(:metrics, metrics)
       |> schedule_gnmi_refresh()}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("srql_change", %{"q" => q}, socket) do
    {:noreply, assign(socket, :srql, Map.put(socket.assigns.srql, :draft, to_string(q)))}
  end

  def handle_event("srql_reset", _params, socket) do
    page_path =
      socket.assigns.srql[:page_path] ||
        "/devices/#{socket.assigns.device_uid}/interfaces/#{socket.assigns.interface_uid}"

    query =
      "in:interfaces device_id:\"#{escape_value(socket.assigns.device_uid)}\" " <>
        "interface_uid:\"#{escape_value(socket.assigns.interface_uid)}\" latest:true limit:1"

    {:noreply, push_patch(socket, to: page_path <> "?" <> URI.encode_query(%{"q" => query}))}
  end

  def handle_event("srql_submit", %{"q" => q}, socket) do
    page_path =
      socket.assigns.srql[:page_path] ||
        "/devices/#{socket.assigns.device_uid}/interfaces/#{socket.assigns.interface_uid}"

    query =
      q
      |> to_string()
      |> String.trim()
      |> case do
        "" -> to_string(socket.assigns.srql[:query] || "")
        other -> other
      end

    entity = SRQLPage.entity_from_query(query)

    if is_binary(entity) and entity not in @interface_entities do
      {:noreply, SRQLPage.handle_event(socket, "srql_submit", %{"q" => query}, fallback_path: page_path)}
    else
      {:noreply,
       push_patch(socket,
         to: page_path <> "?" <> URI.encode_query(%{"q" => query})
       )}
    end
  end

  def handle_event("set_interface_metrics_time_range", %{"range" => range}, socket) when range in @valid_time_ranges do
    socket =
      socket
      |> cancel_gnmi_refresh()
      |> assign(:metrics_time_range, range)

    if connected?(socket) and not is_nil(socket.assigns[:interface]) do
      {:noreply, start_interface_metrics_load(socket)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("set_interface_metrics_time_range", _params, socket), do: {:noreply, socket}

  def handle_event("close_metric_modal", _params, socket) do
    {:noreply,
     socket
     |> assign(:metric_modal_open, false)
     |> assign(:metric_modal_metric, nil)}
  end

  def handle_event("update_threshold_form", %{"metric" => params}, socket) do
    # Update form with new values when threshold type changes
    form = params |> MetricThresholdForm.keep_threshold_type(params["name"], socket) |> to_form(as: :metric)
    {:noreply, assign(socket, :metric_form, form)}
  end

  def handle_event("close_group_modal", _params, socket) do
    {:noreply,
     socket
     |> assign(:group_modal_open, false)
     |> assign(:group_modal_group, nil)}
  end

  def handle_event("update_group_form", %{"group" => params}, socket) do
    form = to_form(params, as: :group)
    {:noreply, assign(socket, :group_form, form)}
  end

  def handle_event(event, params, socket) when event in @settings_edits or event in @edit_modals do
    with_update(socket, fn socket ->
      if event in @settings_edits and socket.assigns.settings_unread? do
        {:noreply, put_flash(socket, :error, @settings_unread)}
      else
        case Edits.handle_update_event(event, params, socket) do
          {:noreply, updated_socket} when event in @settings_edits ->
            {:noreply,
             updated_socket
             |> cancel_interface_metrics_load()
             |> schedule_gnmi_refresh()}

          other ->
            other
        end
      end
    end)
  end

  defp with_update(socket, action) do
    case SettingsAuth.authorize_update(socket) do
      {:ok, socket} ->
        socket
        |> assign(:can_update_devices, true)
        |> assign(:settings_access_revoked, false)
        |> action.()

      {:error, socket} ->
        {:noreply, deny_update(socket)}
    end
  end

  defp deny_update(socket) do
    socket
    |> assign(:can_update_devices, false)
    |> assign(:settings_access_revoked, true)
    |> assign(:metric_modal_open, false)
    |> assign(:metric_modal_metric, nil)
    |> assign(:group_modal_open, false)
    |> assign(:group_modal_group, nil)
    |> put_flash(:error, SettingsAuth.denied_message())
  end

  defp load_northbound_interface_history(_scope, _device_uid, _interface_uid, false), do: {[], nil}

  defp load_northbound_interface_history(nil, _device_uid, _interface_uid, true), do: {[], nil}

  defp load_northbound_interface_history(scope, device_uid, interface_uid, true) do
    case NorthboundHistory.list_for_interface(device_uid, interface_uid,
           scope: scope,
           limit: 10,
           exclude_provider_types: [:ansible]
         ) do
      {:ok, entries} ->
        {entries, nil}

      {:error, reason} ->
        Logger.warning("Failed to load northbound interface action history: #{inspect(reason)}")
        {[], "Failed to load action history."}
    end
  end

  defp start_interface_metrics_load(socket) do
    socket =
      socket
      |> cancel_gnmi_refresh()
      |> cancel_interface_metrics_load()

    srql_module = Application.get_env(:serviceradar_web_ng, :srql_module, ServiceRadarWebNG.SRQL)
    device_uid = socket.assigns.device_uid
    interface_uid = socket.assigns.interface_uid
    interface = socket.assigns.interface
    settings = socket.assigns.settings
    scope = socket.assigns.current_scope
    default_time_range = if(socket.assigns[:metric_source] == :gnmi, do: "last_1h", else: "last_24h")
    time_range = socket.assigns[:metrics_time_range] || default_time_range
    request_ref = make_ref()

    socket
    |> assign(:metrics_request_ref, request_ref)
    |> assign(:metrics_loading, true)
    |> start_async({:interface_metrics, device_uid, interface_uid, request_ref}, fn ->
      load_interface_metrics(srql_module, device_uid, interface, settings, scope, time_range: time_range)
    end)
  end

  defp cancel_interface_metrics_load(socket) do
    socket =
      case socket.assigns[:metrics_request_ref] do
        ref when is_reference(ref) ->
          cancel_async(
            socket,
            {:interface_metrics, socket.assigns[:device_uid], socket.assigns[:interface_uid], ref}
          )

        _ ->
          socket
      end

    socket
    |> assign(:metrics_request_ref, nil)
    |> assign(:metrics_loading, false)
  end

  defp schedule_gnmi_refresh(socket) do
    socket = cancel_gnmi_refresh(socket)

    if connected?(socket) and
         socket.assigns[:metric_source] == :gnmi and
         MetricsQuery.enabled?(socket.assigns[:settings], :gnmi) do
      timer =
        Process.send_after(
          self(),
          {:refresh_gnmi_interface_metrics, socket.assigns.device_uid, socket.assigns.interface_uid},
          @gnmi_live_refresh_ms
        )

      assign(socket, :gnmi_refresh_timer, timer)
    else
      socket
    end
  end

  defp cancel_gnmi_refresh(socket) do
    case socket.assigns[:gnmi_refresh_timer] do
      timer when is_reference(timer) ->
        Process.cancel_timer(timer)
        assign(socket, :gnmi_refresh_timer, nil)

      _ ->
        socket
    end
  end

  @impl true
  def render(assigns), do: Page.render(assigns)
end
