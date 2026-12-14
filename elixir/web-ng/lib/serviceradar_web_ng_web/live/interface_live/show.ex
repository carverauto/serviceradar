defmodule ServiceRadarWebNGWeb.InterfaceLive.Show do
  @moduledoc """
  LiveView for displaying detailed interface information.
  """
  use ServiceRadarWebNGWeb, :live_view

  import ServiceRadarWebNGWeb.NorthboundActionComponents, only: [northbound_action_history: 1]

  alias Ash.Error.Changes.InvalidAttribute
  alias ServiceRadar.Automation.Northbound.History, as: NorthboundHistory
  alias ServiceRadar.Inventory.InterfaceMetrics
  alias ServiceRadar.Inventory.InterfaceSettings
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.Dashboard.Plugins.Timeseries
  alias ServiceRadarWebNGWeb.Dashboard.Plugins.Timeseries.Metrics
  alias ServiceRadarWebNGWeb.Helpers.InterfaceTypes
  alias ServiceRadarWebNGWeb.InterfaceLive.MetricsPanels
  alias ServiceRadarWebNGWeb.InterfaceLive.MetricsQuery
  alias ServiceRadarWebNGWeb.InterfaceLive.SnmpMetricNames

  require Logger

  @settings_edits ~w(toggle_metric toggle_favorite save_egress_settings save_metric_settings save_group delete_group)
  @settings_unread "Interface settings could not be loaded. Reload the page to change them."
  @metric_changed "This metric changed after this form was opened. Review the current values below, then save again."
  @submitted_numbers [
    {"value", "Threshold value", nil},
    {"duration_seconds", "Duration", 0},
    {"alert_threshold", "Event count", 1},
    {"alert_window_seconds", "Window", 1},
    {"alert_cooldown_seconds", "Cooldown", 0},
    {"alert_renotify_seconds", "Renotify", 0}
  ]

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
     |> assign(:metrics, %{panels: [], error: nil, message: nil})}
  end

  @impl true
  def handle_params(%{"device_uid" => device_uid, "interface_uid" => interface_uid} = params, uri, socket) do
    scope = socket.assigns.current_scope
    srql_module = Application.get_env(:serviceradar_web_ng, :srql_module, ServiceRadarWebNG.SRQL)

    # Load interface data
    {interface, error} = load_interface(srql_module, device_uid, interface_uid, scope)

    # Load device data for breadcrumb
    {device, _device_error} = load_device(srql_module, device_uid, scope)

    # Load interface settings (favorites, metrics enabled)
    {settings, settings_unread?} =
      case InterfaceSettings.get_by_interface(device_uid, interface_uid, scope: scope, not_found_error?: false) do
        {:ok, settings} -> {settings, false}
        {:error, _reason} -> {nil, true}
      end

    socket = if settings_unread?, do: put_flash(socket, :error, @settings_unread), else: socket

    # Load metrics for this interface
    metric_source = MetricsQuery.source(interface)
    metrics = load_interface_metrics(srql_module, device_uid, interface, settings, scope)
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

    {:noreply,
     socket
     |> assign(:device_uid, device_uid)
     |> assign(:interface_uid, interface_uid)
     |> assign(:interface, interface)
     |> assign(:metric_source, metric_source)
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
     |> assign(:page_title, page_title)}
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

    {:noreply,
     push_patch(socket,
       to: page_path <> "?" <> URI.encode_query(%{"q" => query})
     )}
  end

  def handle_event(event, _params, %{assigns: %{settings_unread?: true}} = socket) when event in @settings_edits,
    do: {:noreply, put_flash(socket, :error, @settings_unread)}

  def handle_event("toggle_metric", %{"metric" => metric_name}, socket) do
    source = socket.assigns.metric_source
    shown? = metric_name in MetricsQuery.selection(socket.assigns.settings, source)

    if metric_name == "Unknown" or not Enum.any?(socket.assigns.available_metrics, &(metric_raw_name(&1) == metric_name)) do
      {:noreply, socket}
    else
      with {:ok, current} <- reload_settings(socket),
           selected = MetricsQuery.selection(current.assigns.settings, source),
           updated = if(shown?, do: List.delete(selected, metric_name), else: Enum.uniq([metric_name | selected])),
           attrs = updated |> Enum.sort() |> MetricsQuery.selection_attrs(source, current.assigns.settings),
           {:ok, updated_settings} <- upsert_chart_settings(current, attrs) do
        {:noreply, refresh_interface_metrics(current, updated_settings)}
      else
        {:error, reason} ->
          {:noreply, put_flash(socket, :error, metrics_save_error(reason, "Failed to update metric selection."))}
      end
    end
  end

  def handle_event("toggle_favorite", _params, socket) do
    device_uid = socket.assigns.device_uid
    interface_uid = socket.assigns.interface_uid
    scope = socket.assigns.current_scope
    current_settings = socket.assigns.settings
    current_favorited = settings_value(current_settings, :favorited)

    case upsert_interface_setting(scope, device_uid, interface_uid, %{
           favorited: not current_favorited
         }) do
      {:ok, updated_settings} ->
        {:noreply,
         socket
         |> assign(:settings, updated_settings)
         |> put_flash(
           :info,
           if(current_favorited, do: "Removed from favorites", else: "Added to favorites")
         )}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Failed to update favorite status")}
    end
  end

  def handle_event("save_egress_settings", %{"egress" => params}, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "devices.update") do
      save_egress_settings(socket, scope, params)
    else
      {:noreply, put_flash(socket, :error, "You do not have permission to update Internet egress settings.")}
    end
  end

  def handle_event("open_metric_modal", %{"metric" => metric_name}, socket) do
    if metric_name == "Unknown" or socket.assigns.metric_source == :sysmon do
      {:noreply, socket}
    else
      {:noreply, show_metric_form(socket, metric_name)}
    end
  end

  def handle_event("close_metric_modal", _params, socket) do
    {:noreply,
     socket
     |> assign(:metric_modal_open, false)
     |> assign(:metric_modal_metric, nil)}
  end

  def handle_event("update_threshold_form", %{"metric" => params}, socket) do
    # Update form with new values when threshold type changes
    form = params |> keep_threshold_type(params["name"], socket) |> to_form(as: :metric)
    {:noreply, assign(socket, :metric_form, form)}
  end

  def handle_event("save_metric_settings", _params, %{assigns: %{metric_source: :sysmon}} = socket),
    do: {:noreply, socket}

  def handle_event("save_metric_settings", %{"metric" => params}, socket) do
    metric_name = params["name"] || params["metric"]

    if is_nil(metric_name) or metric_name == "" do
      {:noreply, put_flash(socket, :error, "Metric name is required")}
    else
      with {:ok, params} <- submitted_numbers(params),
           {:ok, current} <- reload_settings(socket),
           {:shown, true, _current} <- {:shown, same_metric?(socket, current, metric_name), current},
           {:ok, updated_settings} <- save_metric_settings(current, params, metric_name) do
        {:noreply,
         current
         |> refresh_interface_metrics(updated_settings)
         |> assign(:metric_modal_open, false)
         |> assign(:metric_modal_metric, nil)
         |> put_flash(:info, "Metric settings saved")}
      else
        {:invalid, message} ->
          {:noreply, put_flash(socket, :error, message)}

        {:shown, false, current} ->
          {:noreply,
           current
           |> refresh_interface_metrics(current.assigns.settings)
           |> show_metric_form(metric_name)
           |> put_flash(:error, @metric_changed)}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, metrics_save_error(reason, "Failed to save metric settings."))}
      end
    end
  end

  # Chart Group Management Events
  def handle_event("open_group_modal", params, socket) do
    {group, form_values} =
      case find_chart_group(socket, params["group_id"]) do
        nil ->
          {nil, new_group_form_values()}

        group ->
          {group,
           %{
             "id" => group["id"],
             "name" => group["name"],
             "metrics" => group["metrics"] || []
           }}
      end

    form = to_form(form_values, as: :group)

    {:noreply,
     socket
     |> assign(:group_form, form)
     |> assign(:group_modal_group, group)
     |> assign(:group_modal_open, true)}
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

  def handle_event("save_group", %{"group" => params}, socket) do
    group_name = String.trim(params["name"] || "")

    if group_name == "" do
      {:noreply, put_flash(socket, :error, "Group name is required")}
    else
      save_group_with_name(socket, params, group_name)
    end
  end

  def handle_event("delete_group", %{"group_id" => group_id}, socket) do
    with %{} = group <- find_chart_group(socket, group_id),
         {:ok, current} <- reload_settings(socket),
         groups = settings_list_value(current.assigns.settings, :metric_groups),
         true <- group in groups,
         {:ok, updated_settings} <- upsert_chart_settings(current, %{metric_groups: List.delete(groups, group)}) do
      {:noreply,
       current
       |> refresh_interface_metrics(updated_settings)
       |> put_flash(:info, "Chart group deleted")}
    else
      _ ->
        {:noreply, put_flash(socket, :error, "Failed to delete chart group. Reload the page and try again.")}
    end
  end

  defp show_metric_form(socket, metric_name) do
    config = metric_threshold_config(socket.assigns.settings, metric_name)
    form = to_form(metric_form_values(metric_name, config, socket.assigns.interface), as: :metric)

    socket
    |> assign(:metric_form, form)
    |> assign(:metric_modal_metric, metric_name)
    |> assign(:metric_modal_open, true)
  end

  defp same_metric?(shown, current, metric_name) do
    names = InterfaceMetrics.counter_names(metric_name)

    [shown, current] =
      for %{assigns: %{settings: settings}} <- [shown, current] do
        selected = MetricsQuery.selection(settings, :snmp)
        thresholds = settings |> settings_map_value(:metric_thresholds) |> Map.take(names)
        {Enum.filter(names, &(&1 in selected)), %{metric_thresholds: thresholds}}
      end

    elem(shown, 0) == elem(current, 0) and InterfaceMetrics.same_thresholds?(elem(shown, 1), elem(current, 1))
  end

  defp submitted_numbers(params) do
    Enum.reduce_while(@submitted_numbers, {:ok, params}, fn {field, label, min}, {:ok, params} ->
      text = to_string(params[field])
      number = submitted_number(text, min)

      cond do
        text == "" -> {:cont, {:ok, params}}
        number -> {:cont, {:ok, Map.put(params, field, number)}}
        min -> {:halt, {:invalid, "#{label} must be a whole number of at least #{min}."}}
        true -> {:halt, {:invalid, "#{label} must be a number."}}
      end
    end)
  end

  defp submitted_number(text, min) do
    case text |> String.replace(~r/\A(-?)\./, "\\g{1}0.") |> Float.parse() do
      {number, ""} when is_nil(min) -> number
      {number, ""} when number >= min and trunc(number) == number -> trunc(number)
      _ -> nil
    end
  end

  defp save_metric_settings(socket, params, metric_name) do
    %{settings: settings, interface: interface} = socket.assigns
    stored = metric_threshold_config(settings, metric_name)
    config = params |> keep_threshold_type(metric_name, socket) |> edited_metric_config(metric_name, stored, interface)

    if config == stored,
      do: {:ok, settings},
      else: upsert_chart_settings(socket, metric_settings_attrs(settings, metric_name, config))
  end

  defp metric_settings_attrs(settings, metric_name, config) do
    selected = MetricsQuery.selection(settings, :snmp)
    attrs = %{metric_thresholds: settings |> settings_map_value(:metric_thresholds) |> Map.put(metric_name, config)}

    if InterfaceMetrics.evaluated_threshold?([metric_name], metric_name, config) and metric_name not in selected do
      [metric_name | selected] |> Enum.sort() |> MetricsQuery.selection_attrs(:snmp, settings) |> Map.merge(attrs)
    else
      attrs
    end
  end

  defp save_group_with_name(socket, params, group_name) do
    group_id = params["id"]
    group = find_chart_group(socket, group_id)
    metrics = parse_metrics_from_params(params["metrics"])
    added = metrics -- ((group && group["metrics"]) || [])

    with {:ok, current} <- reload_settings(socket),
         %{settings: settings, metric_source: source} = current.assigns,
         groups = settings_list_value(settings, :metric_groups),
         {:ok, updated_groups} <- update_or_create_group(groups, group, group_id, group_name, metrics),
         {:ok, attrs} <- group_settings(source, settings, updated_groups, metrics, added),
         {:ok, updated_settings} <- upsert_chart_settings(current, attrs) do
      {:noreply,
       current
       |> refresh_interface_metrics(updated_settings)
       |> assign(:group_modal_open, false)
       |> assign(:group_modal_group, nil)
       |> put_flash(:info, "Chart group saved")}
    else
      {:error, :invalid_metrics} ->
        {:noreply, put_flash(socket, :error, "Choose at least one available counter.")}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, "Failed to save chart group. Reload the page and try again.")}
    end
  end

  defp group_settings(source, settings, groups, metrics, added) do
    cond do
      metrics == [] or InterfaceMetrics.group_source(%{"metrics" => metrics}) != source ->
        {:error, :invalid_metrics}

      source == :sysmon and added != [] ->
        selected = Enum.uniq(MetricsQuery.selection(settings, :sysmon) ++ added)
        {:ok, selected |> MetricsQuery.selection_attrs(:sysmon) |> Map.put(:metric_groups, groups)}

      true ->
        {:ok, %{metric_groups: groups}}
    end
  end

  defp find_chart_group(_socket, group_id) when group_id in [nil, ""], do: nil

  defp find_chart_group(socket, group_id) do
    socket.assigns.settings
    |> chart_groups(socket.assigns.metric_source)
    |> Enum.find(&(&1["id"] == group_id))
  end

  defp refresh_interface_metrics(socket, settings) do
    srql = Application.get_env(:serviceradar_web_ng, :srql_module, ServiceRadarWebNG.SRQL)
    %{device_uid: uid, interface: interface, current_scope: scope} = socket.assigns

    socket
    |> assign(:settings, settings)
    |> assign(:metrics, load_interface_metrics(srql, uid, interface, settings, scope))
  end

  defp parse_metrics_from_params(metrics) when is_map(metrics) do
    metrics
    |> Enum.filter(fn {_k, v} -> v == "true" or v == true end)
    |> Enum.map(fn {k, _v} -> k end)
    |> Enum.sort()
  end

  defp parse_metrics_from_params(metrics) when is_list(metrics), do: Enum.sort(metrics)
  defp parse_metrics_from_params(_), do: []

  defp update_or_create_group(groups, %{} = group, group_id, group_name, metrics) do
    updated = %{"id" => group_id, "name" => group_name, "metrics" => metrics}

    if group in groups,
      do: {:ok, Enum.map(groups, &if(&1 == group, do: updated, else: &1))},
      else: {:error, :group_changed}
  end

  defp update_or_create_group(_groups, nil, group_id, _group_name, _metrics)
       when is_binary(group_id) and group_id != "", do: {:error, :group_not_found}

  defp update_or_create_group(groups, nil, _group_id, group_name, metrics) do
    new_group = %{
      "id" => Ecto.UUID.generate(),
      "name" => group_name,
      "metrics" => metrics
    }

    {:ok, groups ++ [new_group]}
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

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} srql={@srql} hide_breadcrumb={true}>
      <div class="container mx-auto px-4 py-6 max-w-6xl">
        <%!-- Breadcrumb --%>
        <nav class="text-sm  mb-4">
          <ul>
            <li><.link navigate={~p"/devices"}>Devices</.link></li>
            <li>
              <.link navigate={~p"/devices/#{@device_uid}"}>
                {if @device, do: device_name(@device), else: "Device"}
              </.link>
            </li>
            <li>
              <.link navigate={~p"/devices/#{@device_uid}?tab=interfaces"}>Interfaces</.link>
            </li>
            <li class="text-sr-muted">{@interface_uid}</li>
          </ul>
        </nav>

        <%!-- Loading State --%>
        <div :if={@loading} class="flex items-center justify-center py-12">
          <.ui_spinner size="lg" />
        </div>

        <%!-- Error State --%>
        <div :if={@error && !@loading} class={ui_alert_class(variant: "error", class: "mb-4")}>
          <.icon name="hero-exclamation-triangle" class="size-5" />
          <span>{@error}</span>
        </div>

        <%!-- Interface Details --%>
        <div :if={@interface && !@loading} class="space-y-6">
          <%!-- Header Card --%>
          <div class="sr-ui-card bg-sr-surface border border-sr-line">
            <div class="sr-ui-card-body">
              <div class="flex items-start justify-between">
                <div>
                  <h1 class="text-2xl font-bold">{interface_name(@interface)}</h1>
                  <p :if={interface_description(@interface)} class="text-sr-muted mt-1">
                    {interface_description(@interface)}
                  </p>
                </div>
                <div class="flex gap-2 items-center">
                  <% is_favorited = settings_value(@settings, :favorited) %>
                  <.ui_icon_button
                    type="button"
                    size="sm"
                    variant="ghost"
                    class={if(is_favorited, do: "text-amber-500", else: "text-sr-muted/50")}
                    phx-click="toggle_favorite"
                    title={if is_favorited, do: "Remove from favorites", else: "Add to favorites"}
                    aria-label={
                      if is_favorited, do: "Remove from favorites", else: "Add to favorites"
                    }
                  >
                    <.icon
                      name={if is_favorited, do: "hero-star-solid", else: "hero-star"}
                      class="size-5"
                    />
                  </.ui_icon_button>
                  <.interface_status_badge
                    oper_status={Map.get(@interface, "if_oper_status")}
                    admin_status={Map.get(@interface, "if_admin_status")}
                  />
                </div>
              </div>
            </div>
          </div>

          <%!-- Metrics Graphs Section (positioned at top, below header) --%>
          <div
            :if={@metrics.panels != [] || @metrics.error || @metrics.message}
            class="sr-ui-card bg-sr-surface border border-sr-line"
          >
            <div class="sr-ui-card-body">
              <h2 class="sr-ui-card-title text-lg">
                <.icon name="hero-chart-bar" class="size-5 text-sr-brand" /> Metrics History
              </h2>

              <%!-- Error state --%>
              <div :if={@metrics.error} class="py-4">
                <div class={ui_alert_class("error")}>
                  <.icon name="hero-exclamation-triangle" class="size-4" />
                  <span class="text-sm">{@metrics.error}</span>
                </div>
              </div>

              <%!-- Empty-state message --%>
              <div :if={@metrics.message && @metrics.panels == [] && !@metrics.error} class="py-4">
                <div class={ui_alert_class("info")}>
                  <.icon name="hero-information-circle" class="size-4" />
                  <span class="text-sm">{@metrics.message}</span>
                </div>
              </div>

              <%!-- Metrics panels --%>
              <div :if={@metrics.panels != []} class="space-y-4">
                <%= for {panel, idx} <- Enum.with_index(@metrics.panels) do %>
                  <.live_component
                    module={panel.plugin}
                    id={"interface-detail-metrics-#{@interface_uid}-#{panel.id}-#{idx}"}
                    title={panel.title || "Metrics"}
                    panel_assigns={
                      panel.assigns
                      |> Map.put(:compact, false)
                      |> Map.put(:timezone, @current_scope.user.timezone)
                    }
                  />
                <% end %>
              </div>
            </div>
          </div>

          <.northbound_action_history
            :if={@can_view_northbound_history}
            title="Action History"
            subtitle="Recent actions for this interface"
            entries={@northbound_history}
            error={@northbound_history_error}
            empty_message="No action invocations have been recorded for this interface yet."
            timezone={@current_scope.user.timezone || "Etc/UTC"}
          />

          <%!-- Properties Grid --%>
          <div class="grid grid-cols-1 lg:grid-cols-2 gap-6">
            <%!-- Basic Information --%>
            <div class="sr-ui-card bg-sr-surface border border-sr-line">
              <div class="sr-ui-card-body">
                <h2 class="sr-ui-card-title text-lg">
                  <.icon name="hero-information-circle" class="size-5 text-sr-brand" />
                  Basic Information
                </h2>
                <div class="divide-y divide-sr-line">
                  <.property_row label="Interface ID" value={format_interface_id(@interface)} />
                  <.property_row label="Name" value={Map.get(@interface, "if_name")} />
                  <.property_row label="Description" value={Map.get(@interface, "if_descr")} />
                  <.property_row label="Alias" value={Map.get(@interface, "if_alias")} />
                  <.property_row
                    label="Type"
                    value={InterfaceTypes.humanize(Map.get(@interface, "if_type_name"))}
                    value_title={Map.get(@interface, "if_type_name")}
                  />
                  <.property_row label="ifIndex" value={Map.get(@interface, "if_index")} />
                  <.property_row label="Interface UID" value={@interface_uid} monospace />
                </div>
              </div>
            </div>

            <%!-- Network Information --%>
            <div class="sr-ui-card bg-sr-surface border border-sr-line">
              <div class="sr-ui-card-body">
                <h2 class="sr-ui-card-title text-lg">
                  <.icon name="hero-globe-alt" class="size-5 text-sr-brand" /> Network Information
                </h2>
                <div class="divide-y divide-sr-line">
                  <.property_row
                    label="MAC Address"
                    value={Map.get(@interface, "if_phys_address")}
                    monospace
                  />
                  <.property_row label="IP Addresses" value={format_ip_list(@interface)} monospace />
                  <.property_row label="Speed" value={format_speed(@interface)} />
                  <.property_row label="Duplex" value={Map.get(@interface, "duplex")} />
                  <.property_row label="MTU" value={Map.get(@interface, "if_mtu")} />
                </div>
              </div>
            </div>

            <%!-- Internet Egress Designation --%>
            <div class="sr-ui-card bg-sr-surface border border-sr-line lg:col-span-2">
              <div class="sr-ui-card-body">
                <% egress_enabled = settings_value(@settings, :internet_egress) == true %>
                <% egress_asn = settings_raw_value(@settings, :egress_upstream_asn) %>
                <% egress_vantage = settings_raw_value(@settings, :egress_vantage_id) %>
                <% egress_speed = settings_raw_value(@settings, :egress_port_speed_mbps) %>
                <div class="flex flex-wrap items-center justify-between gap-3">
                  <div>
                    <h2 class="sr-ui-card-title text-lg">
                      <.icon name="hero-arrow-up-right" class="size-5 text-sr-brand" />
                      Internet Egress Designation
                    </h2>
                    <p class="text-xs text-sr-muted mt-0.5">
                      Manually designate this interface as an Internet egress for Dgraph inside-to-outside stitching and God View.
                    </p>
                  </div>
                  <div class="flex flex-wrap items-center gap-2">
                    <.ui_badge
                      :if={egress_enabled}
                      size="sm"
                      variant="info"
                      id="interface-internet-egress-badge"
                    >
                      Internet Egress <span :if={is_integer(egress_asn)}>· AS{egress_asn}</span>
                      <span :if={is_integer(egress_speed)}>· {format_mbps(egress_speed)}</span>
                    </.ui_badge>
                    <.ui_badge :if={!egress_enabled} size="sm" variant="ghost">
                      Not designated
                    </.ui_badge>
                  </div>
                </div>

                <%= if @can_update_devices do %>
                  <.form
                    for={@egress_form}
                    id="interface-egress-form"
                    phx-submit="save_egress_settings"
                    class="mt-4 space-y-4 border-t border-sr-line pt-4"
                  >
                    <input type="hidden" name="egress[internet_egress]" value="false" />
                    <label class="inline-flex items-center gap-2.5 cursor-pointer">
                      <input
                        type="checkbox"
                        name="egress[internet_egress]"
                        value="true"
                        checked={@egress_form[:internet_egress].value in [true, "true", "on", "1"]}
                        class={ui_toggle_class(class: "toggle-info")}
                      />
                      <span class="text-sm font-medium text-sr-ink">
                        Designate as Internet Egress
                      </span>
                    </label>

                    <div class="grid grid-cols-1 md:grid-cols-3 gap-4">
                      <div class="flex flex-col gap-1.5">
                        <label class="text-xs font-medium text-sr-ink" for="egress-upstream-asn">
                          Upstream ISP ASN (optional)
                        </label>
                        <input
                          id="egress-upstream-asn"
                          type="number"
                          min="1"
                          name="egress[egress_upstream_asn]"
                          value={@egress_form[:egress_upstream_asn].value}
                          placeholder="e.g., 174"
                          class={ui_field_class(size: "sm", mono: true)}
                        />
                      </div>

                      <div class="flex flex-col gap-1.5">
                        <label class="text-xs font-medium text-sr-ink" for="egress-vantage-id">
                          Horizon Vantage ID (optional)
                        </label>
                        <input
                          id="egress-vantage-id"
                          type="text"
                          name="egress[egress_vantage_id]"
                          value={@egress_form[:egress_vantage_id].value}
                          placeholder="e.g., vantage-1b3a6111"
                          class={ui_field_class(size: "sm", mono: true)}
                        />
                      </div>

                      <div class="flex flex-col gap-1.5">
                        <label class="text-xs font-medium text-sr-ink" for="egress-port-speed-mbps">
                          Port Speed (Mbps, optional)
                        </label>
                        <input
                          id="egress-port-speed-mbps"
                          type="number"
                          min="1"
                          name="egress[egress_port_speed_mbps]"
                          value={@egress_form[:egress_port_speed_mbps].value}
                          placeholder={egress_speed_placeholder(@interface)}
                          class={ui_field_class(size: "sm", mono: true)}
                        />
                      </div>
                    </div>

                    <div class="flex items-center justify-end gap-2">
                      <.ui_button type="submit" size="sm" variant="primary">
                        <.icon name="hero-check" class="size-4" /> Save Egress Settings
                      </.ui_button>
                    </div>
                  </.form>
                <% else %>
                  <div
                    :if={egress_enabled}
                    class="mt-4 grid grid-cols-1 sm:grid-cols-3 gap-4 border-t border-sr-line pt-3 text-xs"
                  >
                    <div>
                      <span class="text-sr-muted">Upstream ASN:</span>
                      <span class="font-mono ml-1">{if egress_asn, do: "AS#{egress_asn}", else: "Auto"}</span>
                    </div>
                    <div>
                      <span class="text-sr-muted">Vantage ID:</span>
                      <span class="font-mono ml-1">{egress_vantage || "Auto"}</span>
                    </div>
                    <div>
                      <span class="text-sr-muted">Port Speed:</span>
                      <span class="font-mono ml-1">{if egress_speed,
                        do: format_mbps(egress_speed),
                        else: "Auto"}</span>
                    </div>
                  </div>
                <% end %>
              </div>
            </div>

            <%!-- Metrics Collection --%>
            <div class="sr-ui-card bg-sr-surface border border-sr-line lg:col-span-2">
              <div class="sr-ui-card-body">
                <h2 class="sr-ui-card-title text-lg">
                  <.icon name="hero-chart-bar" class="size-5 text-sr-brand" />
                  {if @metric_source == :sysmon, do: "Interface Charts", else: "Metrics Collection"}
                </h2>
                <div class="divide-y divide-sr-line">
                  <% selected_metrics = MetricsQuery.selection(@settings, @metric_source) %>
                  <.sysmon_metrics
                    :if={@metric_source == :sysmon}
                    metrics={@available_metrics}
                    selected={selected_metrics}
                    can_edit={@can_update_devices}
                  />
                  <div :if={@metric_source == :snmp && @available_metrics != []} class="py-3">
                    <div class="flex items-start justify-between gap-4">
                      <p class="text-xs text-sr-muted">
                        Enable SNMP collection per metric and configure events and alerts.
                      </p>
                      <% enabled = MetricsQuery.enabled?(@settings, @metric_source) %>
                      <.ui_badge size="sm" variant={if(enabled, do: "success", else: "ghost")}>
                        {if enabled, do: "Enabled", else: "Disabled"}
                      </.ui_badge>
                    </div>
                    <p :if={selected_metrics == []} class="text-xs text-warning mt-2">
                      Select at least one metric to enable collection.
                    </p>
                  </div>
                  <div
                    :if={@metric_source == :snmp && @available_metrics != []}
                    class="py-3 space-y-3"
                  >
                    <h3 class="text-sm font-medium">Available Metrics</h3>
                    <div class="grid grid-cols-1 sm:grid-cols-2 gap-2">
                      <.available_metric_card
                        :for={metric <- @available_metrics}
                        metric={metric}
                        enabled={metric_selected?(metric, selected_metrics)}
                        event_enabled={
                          metric_event_enabled?(@settings, metric, @interface)
                        }
                        alert_enabled={
                          metric_alert_enabled?(@settings, metric, @interface)
                        }
                        threshold_skipped={
                          invalid_percentage?(
                            metric_raw_name(metric),
                            config_value(metric_threshold_config(@settings, metric), :threshold_type)
                          )
                        }
                      />
                    </div>
                  </div>
                  <div :if={@available_metrics == []} class="py-3">
                    <div class="flex items-start gap-2 text-sr-muted">
                      <.icon name="hero-question-mark-circle" class="size-4 mt-0.5" />
                      <div>
                        <span class="text-sm">Available metrics unknown</span>
                        <p class="text-xs mt-0.5">
                          No SNMP counters were reported for this interface. Check SNMP access and run interface discovery.
                        </p>
                      </div>
                    </div>
                  </div>
                  <%!-- Chart Groups Section --%>
                  <% metric_groups = chart_groups(@settings, @metric_source) %>
                  <div
                    :if={@available_metrics != [] || metric_groups != []}
                    class="py-3 space-y-3 border-t border-sr-line"
                  >
                    <div class="flex flex-wrap items-center justify-between gap-2">
                      <div>
                        <h3 class="text-sm font-medium">Composite Charts</h3>
                        <p class="text-xs text-sr-muted">
                          Show metrics with the same units on one chart.
                        </p>
                      </div>
                      <.ui_button
                        type="button"
                        size="xs"
                        variant="primary"
                        phx-click="open_group_modal"
                        disabled={not @can_update_devices or @available_metrics == []}
                      >
                        <.icon name="hero-plus-mini" class="size-3" /> New Group
                      </.ui_button>
                    </div>
                    <div :if={metric_groups != []} class="space-y-2">
                      <.chart_group_card
                        :for={group <- metric_groups}
                        group={group}
                        can_edit={@can_update_devices}
                        available_metrics={@available_metrics}
                      />
                    </div>
                    <div :if={metric_groups == []} class="text-xs text-sr-muted">
                      No chart groups configured. Create a group to combine multiple metrics on a single chart.
                    </div>
                  </div>
                </div>
              </div>
            </div>
          </div>

          <.metric_settings_modal
            :if={@metric_modal_open}
            form={@metric_form}
            metric_name={@metric_modal_metric}
            interface={@interface}
          />

          <.chart_group_modal
            :if={@group_modal_open}
            form={@group_form}
            group={@group_modal_group}
            available_metrics={@available_metrics}
            selected_metrics={MetricsQuery.selection(@settings, @metric_source)}
          />
        </div>

        <%!-- Not Found State --%>
        <div :if={!@interface && !@loading && !@error} class="text-center py-12">
          <.icon name="hero-question-mark-circle" class="size-16 text-sr-ink/30 mx-auto" />
          <h3 class="text-lg font-semibold mt-4">Interface Not Found</h3>
          <p class="text-sr-muted mt-2">
            The requested interface could not be found. Check SNMP access and run interface discovery.
          </p>
          <.ui_button navigate={~p"/devices/#{@device_uid}"} size="sm" variant="primary" class="mt-4">
            Back to Device
          </.ui_button>
        </div>
      </div>
    </Layouts.app>
    """
  end

  # ---------------------------------------------------------------------------
  # Components
  # ---------------------------------------------------------------------------

  attr :label, :string, required: true
  attr :value, :any, required: true
  attr :monospace, :boolean, default: false
  attr :value_title, :string, default: nil

  defp property_row(assigns) do
    ~H"""
    <div class="py-3 flex justify-between gap-4">
      <span class="text-sm text-sr-muted shrink-0">{@label}</span>
      <span
        class={[
          "text-sm text-right",
          @monospace && "font-mono",
          is_nil(@value) || (@value == "" && "text-sr-muted")
        ]}
        title={@value_title}
      >
        {format_value(@value)}
      </span>
    </div>
    """
  end

  attr :metrics, :list, required: true
  attr :selected, :list, required: true
  attr :can_edit, :boolean, required: true

  defp sysmon_metrics(assigns) do
    ~H"""
    <div id="sysmon-interface-metrics" class="space-y-3 py-3">
      <div class="flex flex-wrap items-center justify-between gap-2">
        <span class="text-sm font-medium">Sysmon agent</span>
        <.ui_badge size="sm" variant="ghost">
          {length(@selected)} of {length(@metrics)} selected
        </.ui_badge>
      </div>
      <p class="text-sm text-sr-muted">
        Select the rates to chart. The agent keeps collecting when you hide a rate.
      </p>
      <div class="grid grid-cols-1 gap-2 sm:grid-cols-2">
        <%= for metric <- @metrics do %>
          <% selected = metric_selected?(metric, @selected) %>
          <button
            type="button"
            aria-pressed={to_string(selected)}
            disabled={not @can_edit}
            phx-click="toggle_metric"
            phx-value-metric={metric_raw_name(metric)}
            class={[
              "flex min-w-0 items-center gap-3 rounded-lg border p-3 text-left text-sm transition disabled:cursor-not-allowed focus-visible:outline-2 focus-visible:outline-sr-brand",
              if(selected,
                do: "border-sr-brand bg-sr-brand/5",
                else: "border-sr-line bg-sr-subtle/50 enabled:hover:border-sr-brand/50"
              )
            ]}
          >
            <.icon
              name={if selected, do: "hero-check-circle-solid", else: "hero-plus-circle"}
              class={["size-5 shrink-0", if(selected, do: "text-sr-brand", else: "text-sr-muted")]}
            />
            <span class="min-w-0 flex-1 font-medium">{metric_display_name(metric)}</span>
            <span class="shrink-0 text-xs text-sr-muted">
              {if metric["category"] == "traffic", do: "B/s", else: "packets/s"}
            </span>
          </button>
        <% end %>
      </div>
    </div>
    """
  end

  attr :metric, :map, required: true
  attr :enabled, :boolean, default: false
  attr :event_enabled, :boolean, default: false
  attr :alert_enabled, :boolean, default: false
  attr :threshold_skipped, :boolean, default: false

  defp available_metric_card(assigns) do
    ~H"""
    <div class={[
      "p-3 rounded-lg border transition",
      @enabled && "border-success bg-success/5",
      !@enabled && "bg-sr-subtle/50 border-sr-line hover:border-sr-brand/50"
    ]}>
      <div class="flex items-start justify-between gap-3">
        <div
          class="flex items-center gap-2 flex-1 cursor-pointer"
          role="button"
          tabindex="0"
          phx-click="open_metric_modal"
          phx-value-metric={metric_raw_name(@metric)}
        >
          <.icon name={metric_category_icon(@metric)} class="size-4 text-sr-brand" />
          <div>
            <span class="text-sm font-medium">{metric_display_name(@metric)}</span>
            <.ui_badge
              :if={metric_supports_64bit?(@metric)}
              size="xs"
              variant="success"
              class="ml-1"
              title="64-bit counter available"
            >
              64-bit
            </.ui_badge>
          </div>
        </div>
        <.ui_button
          type="button"
          size="xs"
          variant={if @enabled, do: "primary", else: "ghost"}
          phx-click="toggle_metric"
          phx-value-metric={metric_raw_name(@metric)}
        >
          {if @enabled, do: "Collecting", else: "Enable"}
        </.ui_button>
      </div>
      <div
        class="mt-2 flex items-center justify-between cursor-pointer"
        role="button"
        tabindex="0"
        phx-click="open_metric_modal"
        phx-value-metric={metric_raw_name(@metric)}
      >
        <div class="flex items-center gap-2 text-xs">
          <.ui_badge
            size="xs"
            variant={if(@event_enabled, do: "info", else: "ghost")}
            title={if(@event_enabled, do: "Events are on", else: "Events are off")}
          >
            <.icon name="hero-bolt" class="size-3" /> Event
          </.ui_badge>
          <.ui_badge
            size="xs"
            variant={if(@alert_enabled, do: "success", else: "ghost")}
            title={if(@alert_enabled, do: "Alerts are on", else: "Alerts are off")}
          >
            <.icon name="hero-bell-alert" class="size-3" /> Alert
          </.ui_badge>
          <.ui_badge
            :if={@threshold_skipped}
            size="xs"
            variant="warning"
            title="A percentage threshold applies to octet counters only"
          >
            Threshold skipped
          </.ui_badge>
        </div>
        <span class="text-xs text-sr-muted">
          {metric_category_label(@metric)}
        </span>
      </div>
    </div>
    """
  end

  attr :group, :map, required: true
  attr :available_metrics, :list, default: []

  attr :can_edit, :boolean, required: true

  defp chart_group_card(assigns) do
    metrics = assigns.group["metrics"] || []
    metric_count = length(metrics)

    # Get display names for metrics
    metric_labels =
      metrics
      |> Enum.take(3)
      |> Enum.map(fn metric_name ->
        case Enum.find(assigns.available_metrics, &(metric_raw_name(&1) == metric_name)) do
          nil -> metric_name
          metric -> metric_display_name(metric)
        end
      end)

    remaining = max(0, metric_count - 3)

    assigns =
      assigns
      |> assign(:metric_count, metric_count)
      |> assign(:metric_labels, metric_labels)
      |> assign(:remaining, remaining)

    ~H"""
    <div class="flex items-center justify-between p-3 rounded-lg bg-sr-subtle/50 border border-sr-line">
      <div class="flex-1 min-w-0">
        <div class="flex items-center gap-2">
          <.icon name="hero-chart-bar-square" class="size-4 text-sr-brand" />
          <span class="text-sm font-medium">{@group["name"]}</span>
          <.ui_badge size="xs" variant="ghost">{@metric_count} metrics</.ui_badge>
        </div>
        <div :if={@metric_labels != []} class="text-xs text-sr-muted mt-1 truncate">
          {Enum.join(@metric_labels, ", ")}<span :if={@remaining > 0}> +{@remaining} more</span>
        </div>
        <div :if={@metric_labels == []} class="text-xs text-warning mt-1">
          No metrics selected
        </div>
      </div>
      <div :if={@can_edit} class="flex items-center gap-1">
        <.ui_icon_button
          type="button"
          size="xs"
          variant="ghost"
          phx-click="open_group_modal"
          phx-value-group_id={@group["id"]}
          title="Edit group"
          aria-label="Edit group"
        >
          <.icon name="hero-pencil" class="size-3" />
        </.ui_icon_button>
        <.ui_icon_button
          type="button"
          size="xs"
          variant="ghost"
          class="text-rose-600 dark:text-rose-300"
          phx-click="delete_group"
          phx-value-group_id={@group["id"]}
          data-confirm="Delete this chart group?"
          title="Delete group"
          aria-label="Delete group"
        >
          <.icon name="hero-trash" class="size-3" />
        </.ui_icon_button>
      </div>
    </div>
    """
  end

  attr :form, :any, required: true
  attr :group, :map, default: nil
  attr :available_metrics, :list, default: []
  attr :selected_metrics, :list, default: []

  defp chart_group_modal(assigns) do
    catalog = Enum.filter(assigns.available_metrics, &is_map/1)
    stored = if assigns.group, do: assigns.group["metrics"] || [], else: []

    undiscovered =
      for name <- Enum.uniq(stored) -- Enum.map(catalog, &metric_raw_name/1),
          do: %{"name" => name, "category" => "not discovered"}

    available_metrics =
      (catalog ++ undiscovered)
      |> Enum.map(fn m ->
        name = metric_raw_name(m)
        display = metric_display_name(m)
        category = Map.get(m, "category") || Map.get(m, :category) || "unknown"
        %{name: name, display: display, category: category}
      end)
      |> Enum.sort_by(& &1.display)

    # Get currently selected metrics in the group
    group_metrics = assigns.form[:metrics].value || []

    group_metrics =
      cond do
        is_list(group_metrics) ->
          group_metrics

        is_map(group_metrics) ->
          Enum.filter(Map.keys(group_metrics), &(group_metrics[&1] == "true"))

        true ->
          []
      end

    is_editing = assigns.group != nil

    assigns =
      assigns
      |> assign(:available_metrics, available_metrics)
      |> assign(:group_metrics, group_metrics)
      |> assign(:is_editing, is_editing)

    ~H"""
    <dialog
      id="interface-group-modal"
      class="sr-ui-modal sr-ui-modal-open"
      phx-hook="DialogTopLayer"
      data-cancel="close_group_modal"
    >
      <div class="sr-ui-modal-box sr-ui-modal-box-form">
        <form method="dialog">
          <.ui_icon_button
            phx-click="close_group_modal"
            size="sm"
            variant="ghost"
            class="absolute right-2 top-2"
          >
            x
          </.ui_icon_button>
        </form>

        <h3 class="text-lg font-bold">
          {if @is_editing, do: "Edit Chart Group", else: "Create Chart Group"}
        </h3>
        <p class="text-sm text-sr-muted mt-1">
          Select metrics to group. Bytes and packets use separate charts.
        </p>

        <.form
          for={@form}
          id="chart-group-form"
          phx-submit="save_group"
          phx-change="update_group_form"
          class="space-y-4 mt-4"
        >
          <input type="hidden" name="group[id]" value={@form[:id].value} />

          <div class="flex flex-col gap-1.5">
            <label class="flex items-center justify-between gap-2">
              <span class="text-sm font-medium text-sr-ink">Group Name</span>
            </label>
            <input
              type="text"
              name="group[name]"
              value={@form[:name].value}
              placeholder="e.g., Traffic, Errors, etc."
              class={ui_field_class(class: "w-full")}
              required
            />
          </div>

          <div class="flex flex-col gap-1.5">
            <label class="flex items-center justify-between gap-2">
              <span class="text-sm font-medium text-sr-ink">Metrics</span>
              <span class="text-xs text-sr-muted">
                Select compatible metrics to combine
              </span>
            </label>
            <div class="border border-sr-line rounded-lg p-3 max-h-64 overflow-y-auto space-y-1">
              <div
                :if={@available_metrics == []}
                class="text-sm text-sr-muted py-2 text-center"
              >
                No metrics available. Enable metric discovery first.
              </div>
              <label
                :for={metric <- @available_metrics}
                class={[
                  "flex items-center gap-3 p-2 rounded-lg cursor-pointer hover:bg-sr-subtle transition",
                  metric.name in @group_metrics && "bg-sr-brand/10"
                ]}
              >
                <input
                  type="checkbox"
                  name={"group[metrics][#{metric.name}]"}
                  value="true"
                  checked={metric.name in @group_metrics}
                  class={ui_checkbox_class()}
                />
                <div class="flex-1 min-w-0">
                  <span class="text-sm font-medium">{metric.display}</span>
                  <span class="text-xs text-sr-muted ml-2">({metric.name})</span>
                </div>
                <.ui_badge size="xs" variant="ghost">{metric.category}</.ui_badge>
              </label>
            </div>
            <div class="flex items-center justify-between gap-2">
              <span class="text-xs text-sr-muted">
                Tip: Combine metrics with the same unit (e.g., inbound + outbound traffic)
              </span>
            </div>
          </div>

          <div class="sr-ui-modal-action">
            <.ui_button type="button" phx-click="close_group_modal" size="sm" variant="ghost">
              Cancel
            </.ui_button>
            <.ui_button type="submit" variant="primary">
              <.icon name="hero-check" class="size-4" />
              {if @is_editing, do: "Update Group", else: "Create Group"}
            </.ui_button>
          </div>
        </.form>
      </div>
      <form method="dialog" class="sr-ui-modal-backdrop">
        <button phx-click="close_group_modal">close</button>
      </form>
    </dialog>
    """
  end

  attr :form, :any, required: true
  attr :metric_name, :string, required: true
  attr :interface, :map, default: nil

  defp metric_settings_modal(assigns) do
    # Extract interface speed for percentage threshold context
    interface_speed_bps = InterfaceMetrics.link_speed_bps(assigns.interface)

    assigns =
      assigns
      |> assign(:interface_speed_bps, interface_speed_bps)
      |> assign(:has_speed_data, has_interface_speed?(assigns.interface))
      |> assign(:octets, InterfaceMetrics.octet_counter?(assigns.metric_name))
      |> assign(:percentage_available, percentage_available?(assigns.metric_name, assigns.interface))
      |> assign(:unit, threshold_unit(assigns.form[:threshold_type].value, assigns.metric_name))

    ~H"""
    <dialog
      id="interface-metric-modal"
      class="sr-ui-modal sr-ui-modal-open"
      phx-hook="DialogTopLayer"
      data-cancel="close_metric_modal"
    >
      <div class="sr-ui-modal-box sr-ui-modal-box-lg">
        <form method="dialog">
          <.ui_icon_button
            phx-click="close_metric_modal"
            size="sm"
            variant="ghost"
            class="absolute right-2 top-2"
          >
            x
          </.ui_icon_button>
        </form>

        <h3 class="text-lg font-bold">Configure {@metric_name} metric</h3>
        <p class="text-sm text-sr-muted mt-1">
          Tune event creation and alert promotion for this metric.
        </p>

        <.form
          for={@form}
          id="metric-settings-form"
          phx-submit="save_metric_settings"
          phx-change="update_threshold_form"
          class="space-y-6 mt-4"
        >
          <input type="hidden" name="metric[name]" value={@metric_name} />

          <div class="space-y-3">
            <div class="flex items-center justify-between">
              <div>
                <span class="text-sm font-semibold">Event Threshold</span>
                <p class="text-xs text-sr-muted">
                  Create an event when this metric crosses the threshold.
                </p>
              </div>
              <input type="hidden" name="metric[enabled]" value="false" />
              <input
                type="checkbox"
                name="metric[enabled]"
                value="true"
                class={ui_toggle_class(class: "toggle-info")}
                checked={Phoenix.HTML.Form.normalize_value("checkbox", @form[:enabled].value)}
              />
            </div>

            <%!-- Threshold Type Selector --%>
            <div class="flex flex-col gap-1.5">
              <label class="flex items-center justify-between gap-2">
                <span class="text-xs font-medium text-sr-ink font-medium">Threshold Type</span>
                <span :if={@octets and !@has_speed_data} class="text-xs text-sr-muted text-warning text-xs">
                  <.icon name="hero-exclamation-triangle-mini" class="size-3" />
                  Interface speed unknown
                </span>
              </label>
              <div class="flex gap-2">
                <label class={[
                  "flex flex-1 cursor-pointer items-center justify-center gap-1.5 rounded-sr-control border px-3 py-2 text-sm font-semibold transition-colors",
                  @form[:threshold_type].value != "percentage" &&
                    "border-transparent bg-sr-brand text-sr-on-brand shadow-sr-button",
                  @form[:threshold_type].value == "percentage" &&
                    "border-sr-line bg-transparent text-sr-muted hover:bg-sr-subtle hover:text-sr-ink"
                ]}>
                  <input
                    type="radio"
                    name="metric[threshold_type]"
                    value="absolute"
                    class="hidden"
                    checked={@form[:threshold_type].value != "percentage"}
                  />
                  <.icon name="hero-cube" class="size-4" /> Absolute ({threshold_unit("absolute", @metric_name)})
                </label>
                <label class={[
                  "flex flex-1 cursor-pointer items-center justify-center gap-1.5 rounded-sr-control border px-3 py-2 text-sm font-semibold transition-colors",
                  @form[:threshold_type].value == "percentage" &&
                    "border-transparent bg-sr-brand text-sr-on-brand shadow-sr-button",
                  @form[:threshold_type].value != "percentage" &&
                    "border-sr-line bg-transparent text-sr-muted hover:bg-sr-subtle hover:text-sr-ink",
                  !@percentage_available && "pointer-events-none opacity-50"
                ]}>
                  <input
                    type="radio"
                    name="metric[threshold_type]"
                    value="percentage"
                    class="hidden"
                    checked={@form[:threshold_type].value == "percentage"}
                    disabled={!@percentage_available}
                  />
                  <.icon name="hero-chart-pie" class="size-4" /> Percentage (% of speed)
                </label>
              </div>
              <p
                :if={invalid_percentage?(@metric_name, @form[:threshold_type].value)}
                class="text-xs text-warning"
              >
                This percentage is not evaluated because this counter does not measure octets.
                Select Absolute to use the threshold.
              </p>
              <div
                :if={@octets and @has_speed_data}
                class="flex items-center justify-between gap-2"
              >
                <span class="text-xs text-sr-muted">
                  Interface speed: {format_bps(@interface_speed_bps) || "Unknown"}
                </span>
              </div>
            </div>

            <div class="grid grid-cols-1 md:grid-cols-3 gap-4">
              <div class="flex flex-col gap-1.5">
                <label class="flex items-center justify-between gap-2">
                  <span class="text-xs font-medium text-sr-ink">Comparison</span>
                </label>
                <select name="metric[comparison]" class={ui_field_class(size: "sm", class: "w-full")}>
                  <option value="">Select condition</option>
                  <option value="gt" selected={@form[:comparison].value == "gt"}>
                    Greater than (&gt;)
                  </option>
                  <option value="gte" selected={@form[:comparison].value == "gte"}>
                    Greater or equal (&ge;)
                  </option>
                  <option value="lt" selected={@form[:comparison].value == "lt"}>
                    Less than (&lt;)
                  </option>
                  <option value="lte" selected={@form[:comparison].value == "lte"}>
                    Less or equal (&le;)
                  </option>
                  <option value="eq" selected={@form[:comparison].value == "eq"}>
                    Equal to (=)
                  </option>
                  <.stored_option value={@form[:comparison].value} known={~w(gt gte lt lte eq)} />
                </select>
              </div>
              <div class="flex flex-col gap-1.5">
                <label class="flex items-center justify-between gap-2">
                  <span class="text-xs font-medium text-sr-ink">
                    {threshold_value_label(@form[:threshold_type].value)}
                  </span>
                </label>
                <div class={ui_join_class(class: "w-full")}>
                  <input
                    type="number"
                    name="metric[value]"
                    value={@form[:value].value}
                    placeholder={threshold_placeholder(@unit)}
                    min={if @form[:threshold_type].value == "percentage", do: "0", else: nil}
                    max={if @form[:threshold_type].value == "percentage", do: "100", else: nil}
                    step="any"
                    class={ui_field_class(size: "sm", class: "w-full sr-ui-join-item")}
                  />
                  <span class="inline-flex min-h-9 items-center rounded-r-sr-control border border-l-0 border-sr-line bg-sr-subtle px-3 text-sm text-sr-muted">
                    {@unit}
                  </span>
                </div>
              </div>
              <div class="flex flex-col gap-1.5">
                <label class="flex items-center justify-between gap-2">
                  <span class="text-xs font-medium text-sr-ink">Duration (seconds)</span>
                </label>
                <input
                  type="number"
                  name="metric[duration_seconds]"
                  value={@form[:duration_seconds].value}
                  placeholder="0"
                  min="0"
                  class={ui_field_class(size: "sm", class: "w-full")}
                />
              </div>
            </div>

            <div class="grid grid-cols-1 md:grid-cols-2 gap-4">
              <div class="flex flex-col gap-1.5">
                <label class="flex items-center justify-between gap-2">
                  <span class="text-xs font-medium text-sr-ink">Event Severity</span>
                </label>
                <select
                  name="metric[event_severity]"
                  class={ui_field_class(size: "sm", class: "w-full")}
                >
                  <option value="info" selected={@form[:event_severity].value == "info"}>
                    Info
                  </option>
                  <option value="warning" selected={@form[:event_severity].value == "warning"}>
                    Warning
                  </option>
                  <option value="critical" selected={@form[:event_severity].value == "critical"}>
                    Critical
                  </option>
                  <option value="emergency" selected={@form[:event_severity].value == "emergency"}>
                    Emergency
                  </option>
                  <.stored_option
                    value={@form[:event_severity].value}
                    known={~w(info warning critical emergency)}
                  />
                </select>
              </div>
              <div class="flex flex-col gap-1.5">
                <label class="flex items-center justify-between gap-2">
                  <span class="text-xs font-medium text-sr-ink">Event Message</span>
                </label>
                <input
                  type="text"
                  name="metric[event_message]"
                  value={@form[:event_message].value}
                  placeholder="Optional message override"
                  class={ui_field_class(size: "sm", class: "w-full")}
                />
              </div>
            </div>
          </div>

          <div class="sr-ui-divider text-xs text-sr-muted">Alert Promotion</div>

          <div class="space-y-3">
            <div class="flex items-center justify-between">
              <div>
                <span class="text-sm font-semibold">Enable Alerts</span>
                <p class="text-xs text-sr-muted">
                  Promote metric events into alerts when thresholds are met.
                </p>
              </div>
              <input
                type="checkbox"
                name="metric[alert_enabled]"
                value="true"
                class={ui_toggle_class(class: "toggle-success")}
                checked={@form[:alert_enabled].value}
              />
            </div>

            <div class="grid grid-cols-1 md:grid-cols-3 gap-4">
              <div class="flex flex-col gap-1.5">
                <label class="flex items-center justify-between gap-2">
                  <span class="text-xs font-medium text-sr-ink">Event Count</span>
                </label>
                <input
                  type="number"
                  name="metric[alert_threshold]"
                  value={@form[:alert_threshold].value}
                  min="1"
                  class={ui_field_class(size: "sm", class: "w-full")}
                />
              </div>
              <div class="flex flex-col gap-1.5">
                <label class="flex items-center justify-between gap-2">
                  <span class="text-xs font-medium text-sr-ink">Window (seconds)</span>
                </label>
                <input
                  type="number"
                  name="metric[alert_window_seconds]"
                  value={@form[:alert_window_seconds].value}
                  min="1"
                  class={ui_field_class(size: "sm", class: "w-full")}
                />
              </div>
              <div class="flex flex-col gap-1.5">
                <label class="flex items-center justify-between gap-2">
                  <span class="text-xs font-medium text-sr-ink">Cooldown (seconds)</span>
                </label>
                <input
                  type="number"
                  name="metric[alert_cooldown_seconds]"
                  value={@form[:alert_cooldown_seconds].value}
                  min="0"
                  class={ui_field_class(size: "sm", class: "w-full")}
                />
              </div>
            </div>

            <div class="grid grid-cols-1 md:grid-cols-2 gap-4">
              <div class="flex flex-col gap-1.5">
                <label class="flex items-center justify-between gap-2">
                  <span class="text-xs font-medium text-sr-ink">Renotify (seconds)</span>
                </label>
                <input
                  type="number"
                  name="metric[alert_renotify_seconds]"
                  value={@form[:alert_renotify_seconds].value}
                  min="0"
                  class={ui_field_class(size: "sm", class: "w-full")}
                />
              </div>
              <div class="flex flex-col gap-1.5">
                <label class="flex items-center justify-between gap-2">
                  <span class="text-xs font-medium text-sr-ink">Alert Severity</span>
                </label>
                <select
                  name="metric[alert_severity]"
                  class={ui_field_class(size: "sm", class: "w-full")}
                >
                  <option :if={@form[:alert_severity].value == ""} value="" selected>
                    Select severity
                  </option>
                  <option value="info" selected={@form[:alert_severity].value == "info"}>
                    Info
                  </option>
                  <option value="warning" selected={@form[:alert_severity].value == "warning"}>
                    Warning
                  </option>
                  <option value="critical" selected={@form[:alert_severity].value == "critical"}>
                    Critical
                  </option>
                  <option value="emergency" selected={@form[:alert_severity].value == "emergency"}>
                    Emergency
                  </option>
                  <.stored_option
                    value={@form[:alert_severity].value}
                    known={~w(info warning critical emergency)}
                  />
                </select>
              </div>
            </div>

            <div class="grid grid-cols-1 md:grid-cols-2 gap-4">
              <div class="flex flex-col gap-1.5">
                <label class="flex items-center justify-between gap-2">
                  <span class="text-xs font-medium text-sr-ink">Alert Title</span>
                </label>
                <input
                  type="text"
                  name="metric[alert_title]"
                  value={@form[:alert_title].value}
                  placeholder="Optional title override"
                  class={ui_field_class(size: "sm", class: "w-full")}
                />
              </div>
              <div class="flex flex-col gap-1.5">
                <label class="flex items-center justify-between gap-2">
                  <span class="text-xs font-medium text-sr-ink">Alert Description</span>
                </label>
                <input
                  type="text"
                  name="metric[alert_description]"
                  value={@form[:alert_description].value}
                  placeholder="Optional description override"
                  class={ui_field_class(size: "sm", class: "w-full")}
                />
              </div>
            </div>
          </div>

          <div class="sr-ui-modal-action">
            <.ui_button type="button" phx-click="close_metric_modal" size="sm" variant="ghost">
              Cancel
            </.ui_button>
            <.ui_button type="submit" variant="primary">
              <.icon name="hero-check" class="size-4" /> Save Settings
            </.ui_button>
          </div>
        </.form>
      </div>
      <form method="dialog" class="sr-ui-modal-backdrop">
        <button phx-click="close_metric_modal">close</button>
      </form>
    </dialog>
    """
  end

  attr :value, :any, required: true
  attr :known, :list, required: true

  defp stored_option(assigns) do
    ~H"""
    <option :if={@value not in [nil, "" | @known]} value={@value} selected>{@value}</option>
    """
  end

  attr :oper_status, :any, required: true
  attr :admin_status, :any, required: true

  defp interface_status_badge(assigns) do
    ~H"""
    <div class="flex gap-2">
      <.ui_badge
        size="sm"
        variant={oper_status_variant(@oper_status)}
        class="min-w-[4.5rem]"
      >
        <.icon name={oper_status_icon(@oper_status)} class="size-3" />
        {oper_status_text(@oper_status)}
      </.ui_badge>
      <.ui_badge
        :if={@admin_status}
        size="sm"
        variant={admin_status_variant(@admin_status)}
        class="min-w-[5rem]"
      >
        <.icon name={admin_status_icon(@admin_status)} class="size-3" />
        {admin_status_text(@admin_status)}
      </.ui_badge>
    </div>
    """
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp load_interface(srql_module, device_uid, interface_uid, scope) do
    query =
      "in:interfaces device_id:\"#{escape_value(device_uid)}\" " <>
        "interface_uid:\"#{escape_value(interface_uid)}\" latest:true limit:1"

    case srql_module.query(query, %{scope: scope}) do
      {:ok, %{"results" => [result | _]}} when is_map(result) ->
        {result, nil}

      {:ok, %{"results" => []}} ->
        {nil, nil}

      {:ok, _} ->
        {nil, nil}

      {:error, reason} ->
        {nil, "Failed to load interface: #{inspect(reason)}"}
    end
  end

  # include_retired:true: a device marked source_retired still has its detail pages.
  defp load_device(srql_module, device_uid, scope) do
    query = "in:devices uid:\"#{escape_value(device_uid)}\" include_retired:true limit:1"

    case srql_module.query(query, %{scope: scope}) do
      {:ok, %{"results" => [result | _]}} when is_map(result) ->
        {result, nil}

      _ ->
        {nil, nil}
    end
  end

  defp load_interface_metrics(_srql_module, _device_uid, nil, _settings, _scope) do
    %{panels: [], error: nil, message: nil}
  end

  defp load_interface_metrics(srql_module, device_uid, interface, settings, scope) do
    source = MetricsQuery.source(interface)

    cond do
      source == :sysmon and not MetricsQuery.enabled?(settings, source) ->
        %{panels: [], error: nil, message: "Select a Sysmon counter under Interface Charts to see its history."}

      not MetricsQuery.enabled?(settings, source) ->
        %{
          panels: [
            interface_metrics_empty_panel(
              :disabled,
              "Metrics collection disabled",
              "Enable SNMP metrics collection and select at least one metric for this interface."
            )
          ],
          error: nil,
          message: nil
        }

      is_nil(Map.get(interface, "if_index")) ->
        %{
          panels: [
            interface_metrics_empty_panel(
              :disabled,
              "Missing SNMP interface index",
              "This interface has no ifIndex, so SNMP metric samples cannot be matched to it."
            )
          ],
          error: nil,
          message: nil
        }

      true ->
        fetch_interface_metrics(srql_module, device_uid, interface, settings, scope)
    end
  end

  defp fetch_interface_metrics(srql_module, device_uid, interface, settings, scope) do
    if_index = Map.get(interface, "if_index")

    # SRQL agg:rate returns per-second rates; Timeseries uses rate_mode :rate
    # below only for units/labels, never for a second client-side delta.
    source = MetricsQuery.source(interface)
    query = MetricsQuery.build_counter_query(device_uid, if_index, metric_query_names(settings, source), source)

    # Get interface speed for proper graph scaling (bps -> bytes per second)
    if_speed_bps = InterfaceMetrics.link_speed_bps(interface)
    if_speed_bytes_per_sec = if is_number(if_speed_bps), do: if_speed_bps / 8

    # Get user-defined metric groups for composite charts
    metric_groups = chart_groups(settings, source)

    reference_lines = metric_threshold_reference_lines(settings, if_speed_bytes_per_sec)

    case srql_module.query(query, %{scope: scope}) do
      {:ok, %{"results" => results} = response} when is_list(results) and results != [] ->
        panels = build_metrics_panels(response, if_speed_bytes_per_sec, metric_groups, reference_lines)
        %{panels: panels, error: nil, message: nil}

      {:ok, %{"results" => []}} when source == :sysmon ->
        %{
          panels: [],
          error: nil,
          message: "No Sysmon rates for this interface in the last 24 hours. Check the agent’s network metrics."
        }

      {:ok, %{"results" => []}} ->
        %{
          panels: [
            interface_metrics_empty_panel(
              :no_data,
              "No metrics data available yet",
              "SNMP metrics are enabled, but no samples matched this interface in the last 24 hours."
            )
          ],
          error: nil,
          message: nil
        }

      {:error, reason} ->
        Logger.warning("Interface metrics failed to load",
          device_uid: device_uid,
          if_index: if_index,
          reason: inspect(reason)
        )

        if source == :sysmon do
          %{panels: [], error: "Could not load Sysmon rates for this interface.", message: nil}
        else
          %{
            panels: [
              interface_metrics_empty_panel(
                :query_error,
                "Metrics query failed",
                "SNMP metric samples could not be loaded for this interface. Check logs and SNMP settings."
              )
            ],
            error: nil,
            message: nil
          }
        end

      _ ->
        %{panels: [], error: nil, message: nil}
    end
  end

  defp interface_metrics_empty_panel(kind, title, detail) do
    %{
      id: "empty-state",
      plugin: Timeseries,
      title: "Metrics History",
      assigns: %{
        series_points: [],
        chart_mode: :single,
        rate_mode: :rate,
        empty_state: %{
          kind: kind,
          title: title,
          detail: detail,
          link_href: ~p"/settings/snmp",
          link_label: "SNMP settings"
        }
      }
    }
  end

  # Use the same SRQL decoder for grouped and individual charts. The renderer
  # needs the original counter names to distinguish packet rates from bytes.
  defp build_metrics_panels(response, speed, groups, reference_lines) do
    rows = Map.get(response, "results", [])
    opts = [max_speed_bytes_per_sec: speed, reference_lines: reference_lines]

    grouped =
      Enum.flat_map(groups, fn group ->
        names = group["metrics"] || []
        selected = Enum.filter(rows, &SnmpMetricNames.selected?(metric_result_name(&1), names))
        title = group["name"] || "Combined Chart"

        response
        |> Map.put("results", selected)
        |> MetricsPanels.from_srql(Keyword.merge(opts, id: "group-#{group["id"]}", title: title))
        |> Enum.map(fn panel ->
          assigns = Map.merge(panel.assigns, %{combine_all_series: true, combined_title: title, group_id: group["id"]})
          %{panel | assigns: assigns}
        end)
      end)

    grouped_names = Enum.flat_map(groups, &(&1["metrics"] || []))
    remaining = Enum.reject(rows, &SnmpMetricNames.selected?(metric_result_name(&1), grouped_names))
    individual = MetricsPanels.from_srql(Map.put(response, "results", remaining), opts)

    grouped ++ individual
  end

  defp metric_result_name(row), do: row["metric_name"] || row[:metric_name] || row["series"] || row[:series]

  defp metric_threshold_reference_lines(settings, max_speed_bytes_per_sec) do
    settings
    |> settings_map_value(:metric_thresholds)
    |> Enum.map(fn {metric_name, config} ->
      metric_threshold_reference_line(settings, to_string(metric_name), config, max_speed_bytes_per_sec)
    end)
    |> Enum.reject(&is_nil/1)
  end

  defp metric_threshold_reference_line(settings, metric_name, config, max_speed_bytes_per_sec) do
    with true <- InterfaceMetrics.evaluated_threshold?(settings.metrics_selected, metric_name, config),
         threshold_value when is_number(threshold_value) <-
           threshold_chart_value(metric_name, config, max_speed_bytes_per_sec) do
      %{
        value: threshold_value,
        label: threshold_reference_label(metric_name, config),
        severity: InterfaceMetrics.event_severity(config),
        series: metric_name
      }
    else
      _ -> nil
    end
  end

  defp threshold_chart_value(metric_name, config, max_speed_bytes_per_sec) do
    value = InterfaceMetrics.threshold_number(config_value(config, :value))
    octets? = InterfaceMetrics.octet_counter?(metric_name)

    case {config_value(config, :threshold_type), octets?, max_speed_bytes_per_sec, value} do
      {"percentage", true, speed, percent} when is_number(speed) and speed > 0 and is_number(percent) ->
        speed * percent / 100.0

      {"percentage", _, _, _} ->
        nil

      {_, _, _, number} when is_number(number) ->
        number

      _ ->
        nil
    end
  end

  defp threshold_reference_label(metric_name, config) do
    comparison =
      config
      |> config_value(:comparison)
      |> to_string()
      |> String.downcase()
      |> comparison_symbol()

    value = config_value(config, :value)

    case config_value(config, :threshold_type) do
      "percentage" -> "#{format_metric_series_name(metric_name)} #{comparison} #{value}%"
      _ -> "#{format_metric_series_name(metric_name)} #{comparison} #{value}"
    end
  end

  defp comparison_symbol("gt"), do: ">"
  defp comparison_symbol("gte"), do: ">="
  defp comparison_symbol("lt"), do: "<"
  defp comparison_symbol("lte"), do: "<="
  defp comparison_symbol("eq"), do: "="
  defp comparison_symbol(_), do: "threshold"

  # Format metric name for display in chart legend
  defp format_metric_series_name(name) when is_binary(name) do
    case SnmpMetricNames.base_name(name) do
      "ifInOctets" -> "Inbound"
      "ifOutOctets" -> "Outbound"
      "ifHCInOctets" -> "Inbound"
      "ifHCOutOctets" -> "Outbound"
      "ifInErrors" -> "In Errors"
      "ifOutErrors" -> "Out Errors"
      "ifInDiscards" -> "In Discards"
      "ifOutDiscards" -> "Out Discards"
      "ifInUcastPkts" -> "In Packets"
      "ifOutUcastPkts" -> "Out Packets"
      "ifHCInUcastPkts" -> "In Packets"
      "ifHCOutUcastPkts" -> "Out Packets"
      other -> other
    end
  end

  defp format_metric_series_name(name), do: to_string(name)

  defp chart_groups(settings, source) do
    settings
    |> settings_list_value(:metric_groups)
    |> Enum.filter(&(InterfaceMetrics.group_source(&1) == source))
  end

  # A hidden Sysmon counter stays hidden in its groups; SNMP groups chart every member.
  defp metric_query_names(settings, :sysmon), do: MetricsQuery.selection(settings, :sysmon)

  defp metric_query_names(settings, :snmp) do
    grouped_metrics = settings |> chart_groups(:snmp) |> Enum.flat_map(&(&1["metrics"] || []))
    MetricsQuery.selection(settings, :snmp) ++ MetricsQuery.selected_metrics(grouped_metrics, :snmp)
  end

  defp escape_value(value) when is_binary(value) do
    String.replace(value, "\"", "\\\"")
  end

  defp interface_name(iface) do
    Map.get(iface, "if_name") ||
      Map.get(iface, "if_descr") ||
      Map.get(iface, "if_alias") ||
      "Unknown Interface"
  end

  defp interface_description(iface) do
    name = interface_name(iface)
    descr = Map.get(iface, "if_descr")

    if descr && descr != name, do: descr
  end

  defp device_name(device) do
    Map.get(device, "name") ||
      Map.get(device, "hostname") ||
      Map.get(device, "ip") ||
      "Device"
  end

  defp format_interface_id(iface) do
    case Map.get(iface, "if_index") do
      nil -> Map.get(iface, "interface_uid")
      idx when is_integer(idx) -> Integer.to_string(idx)
      idx -> idx
    end
  end

  defp format_ip_list(iface) do
    case Map.get(iface, "ip_addresses", []) do
      list when is_list(list) and list != [] -> Enum.join(list, ", ")
      _ -> nil
    end
  end

  defp format_speed(iface) do
    bps = Map.get(iface, "speed_bps") || Map.get(iface, "if_speed")
    format_bps(bps)
  end

  defp format_bps(nil), do: nil

  defp format_bps(bps) when is_number(bps) do
    cond do
      bps >= 1_000_000_000_000 -> "#{Float.round(bps / 1_000_000_000_000 * 1.0, 1)} Tbps"
      bps >= 1_000_000_000 -> "#{Float.round(bps / 1_000_000_000 * 1.0, 1)} Gbps"
      bps >= 1_000_000 -> "#{Float.round(bps / 1_000_000 * 1.0, 1)} Mbps"
      bps >= 1_000 -> "#{Float.round(bps / 1_000 * 1.0, 1)} Kbps"
      true -> "#{bps} bps"
    end
  end

  defp format_value(nil), do: "—"
  defp format_value(""), do: "—"
  defp format_value(value) when is_list(value), do: Enum.join(value, ", ")
  defp format_value(value), do: to_string(value)

  # Status styling functions
  defp oper_status_variant(1), do: "success"
  defp oper_status_variant(2), do: "error"
  defp oper_status_variant(3), do: "warning"
  defp oper_status_variant(_), do: "ghost"

  defp oper_status_icon(1), do: "hero-arrow-up-circle"
  defp oper_status_icon(2), do: "hero-arrow-down-circle"
  defp oper_status_icon(3), do: "hero-beaker"
  defp oper_status_icon(_), do: "hero-question-mark-circle"

  defp oper_status_text(1), do: "Up"
  defp oper_status_text(2), do: "Down"
  defp oper_status_text(3), do: "Testing"
  defp oper_status_text(_), do: "Unknown"

  defp admin_status_variant(1), do: "success"
  defp admin_status_variant(2), do: "warning"
  defp admin_status_variant(3), do: "info"
  defp admin_status_variant(_), do: "ghost"

  defp admin_status_icon(1), do: "hero-check-circle"
  defp admin_status_icon(2), do: "hero-pause-circle"
  defp admin_status_icon(3), do: "hero-beaker"
  defp admin_status_icon(_), do: "hero-question-mark-circle"

  defp admin_status_text(1), do: "Enabled"
  defp admin_status_text(2), do: "Disabled"
  defp admin_status_text(3), do: "Testing"
  defp admin_status_text(_), do: "Unknown"

  # Interface settings helpers
  defp upsert_interface_setting(_scope, nil, _interface_uid, _attrs), do: {:error, :no_device}
  defp upsert_interface_setting(_scope, _device_uid, nil, _attrs), do: {:error, :no_interface}

  defp upsert_interface_setting(scope, device_uid, interface_uid, attrs, opts \\ []) do
    InterfaceSettings.upsert(device_uid, interface_uid, attrs, scope: scope, context: Map.new(opts))
  end

  defp reload_settings(socket) do
    %{current_scope: scope, device_uid: device_uid, interface_uid: interface_uid} = socket.assigns

    with {:ok, settings} <-
           InterfaceSettings.get_by_interface(device_uid, interface_uid, scope: scope, not_found_error?: false),
         do: {:ok, assign(socket, :settings, settings)}
  end

  defp upsert_chart_settings(socket, attrs) do
    %{current_scope: scope, device_uid: device_uid, interface_uid: interface_uid, metric_source: source} = socket.assigns

    upsert_interface_setting(scope, device_uid, interface_uid, attrs, metric_source: source)
  end

  defp metrics_save_error(reason, summary) do
    errors = if is_struct(reason, Ash.Error.Invalid), do: reason.errors, else: []

    Enum.find_value(errors, "#{summary} Reload the page and try again.", fn
      %InvalidAttribute{field: :metrics_selected, message: message} -> "#{summary} #{message}"
      _error -> nil
    end)
  end

  defp save_egress_settings(socket, scope, params) do
    device_uid = socket.assigns.device_uid
    interface_uid = socket.assigns.interface_uid

    with {:ok, asn} <- parse_optional_pos_int(params["egress_upstream_asn"], "Upstream ISP ASN"),
         {:ok, speed} <- parse_optional_pos_int(params["egress_port_speed_mbps"], "Port Speed (Mbps)") do
      attrs = %{
        internet_egress: param_bool(params["internet_egress"], false),
        egress_upstream_asn: asn,
        egress_vantage_id: params["egress_vantage_id"] |> blank_to_nil() |> trim_if_binary(),
        egress_port_speed_mbps: speed
      }

      case upsert_interface_setting(scope, device_uid, interface_uid, attrs, skip_snmp_config_invalidation: true) do
        {:ok, updated_settings} ->
          {:noreply,
           socket
           |> assign(:settings, updated_settings)
           |> assign(:egress_form, to_form(egress_form_values(updated_settings), as: :egress))
           |> put_flash(:info, "Internet egress settings saved")}

        {:error, _reason} ->
          {:noreply, put_flash(socket, :error, "Failed to save Internet egress settings")}
      end
    else
      {:error, message} ->
        {:noreply,
         socket
         |> assign(:egress_form, to_form(params, as: :egress))
         |> put_flash(:error, message)}
    end
  end

  defp egress_form_values(settings) do
    %{
      "internet_egress" => settings_value(settings, :internet_egress) == true,
      "egress_upstream_asn" => to_form_str(settings_raw_value(settings, :egress_upstream_asn)),
      "egress_vantage_id" => to_form_str(settings_raw_value(settings, :egress_vantage_id)),
      "egress_port_speed_mbps" => to_form_str(settings_raw_value(settings, :egress_port_speed_mbps))
    }
  end

  defp settings_raw_value(nil, _key), do: nil
  defp settings_raw_value(settings, key) when is_map(settings), do: Map.get(settings, key)
  defp settings_raw_value(_, _), do: nil

  defp to_form_str(nil), do: ""
  defp to_form_str(val), do: to_string(val)

  defp trim_if_binary(val) when is_binary(val), do: String.trim(val)
  defp trim_if_binary(val), do: val

  defp parse_optional_pos_int(nil, _label), do: {:ok, nil}

  defp parse_optional_pos_int(val, label) when is_binary(val) do
    trimmed = String.trim(val)

    if trimmed == "" do
      {:ok, nil}
    else
      case Integer.parse(trimmed) do
        {n, ""} when n > 0 -> {:ok, n}
        _ -> {:error, "#{label} must be a positive integer"}
      end
    end
  end

  defp parse_optional_pos_int(val, _label) when is_integer(val) and val > 0, do: {:ok, val}
  defp parse_optional_pos_int(_val, label), do: {:error, "#{label} must be a positive integer"}

  defp egress_speed_placeholder(interface) do
    case InterfaceMetrics.link_speed_bps(interface) do
      bps when is_integer(bps) and bps >= 1_000_000 ->
        "Auto (#{div(bps, 1_000_000)} Mbps)"

      _ ->
        "e.g., 1000"
    end
  end

  defp format_mbps(mbps) when is_integer(mbps) and mbps >= 1_000 do
    if rem(mbps, 1_000) == 0 do
      "#{div(mbps, 1_000)} Gbps"
    else
      "#{Float.round(mbps / 1_000, 1)} Gbps"
    end
  end

  defp format_mbps(mbps) when is_integer(mbps), do: "#{mbps} Mbps"
  defp format_mbps(_), do: nil

  defp settings_value(nil, _key), do: false
  defp settings_value(settings, key) when is_struct(settings), do: Map.get(settings, key, false)
  defp settings_value(settings, key) when is_map(settings), do: Map.get(settings, key, false)
  defp settings_value(_, _), do: false

  defp settings_list_value(nil, _key), do: []

  defp settings_list_value(settings, key) when is_struct(settings), do: normalize_list(Map.get(settings, key))

  defp settings_list_value(settings, key) when is_map(settings), do: normalize_list(Map.get(settings, key))

  defp settings_list_value(_, _), do: []

  defp normalize_list(value) when is_list(value), do: value
  defp normalize_list(_), do: []

  defp settings_map_value(nil, _key), do: %{}

  defp settings_map_value(settings, key) when is_struct(settings), do: normalize_map(Map.get(settings, key))

  defp settings_map_value(settings, key) when is_map(settings), do: normalize_map(Map.get(settings, key))

  defp settings_map_value(_, _), do: %{}

  defp normalize_map(value) when is_map(value), do: value
  defp normalize_map(_), do: %{}

  # Metric settings helpers
  defp metric_threshold_config(settings, metric) do
    metric_name =
      case metric do
        %{} -> metric_raw_name(metric)
        name -> name
      end

    thresholds = settings_map_value(settings, :metric_thresholds)
    normalize_map(Map.get(thresholds, metric_name) || Map.get(thresholds, to_string(metric_name)))
  end

  defp metric_event_enabled?(settings, metric, interface) do
    config = metric_threshold_config(settings, metric)

    InterfaceMetrics.evaluated_threshold?(
      settings_list_value(settings, :metrics_selected),
      metric_raw_name(metric),
      config
    ) and (config_value(config, :threshold_type) != "percentage" or has_interface_speed?(interface))
  end

  defp metric_alert_enabled?(settings, metric, interface) do
    alert = settings |> metric_threshold_config(metric) |> config_value(:alert)

    metric_event_enabled?(settings, metric, interface) and
      InterfaceMetrics.enabled_flag?(config_value(alert, :enabled), false)
  end

  defp metric_form_values(metric_name, config, interface) do
    alert = config_value(config, :alert, %{})
    event = config_value(config, :event, %{})

    %{
      "name" => metric_name,
      "threshold_type" => current_threshold_type(metric_name, config, interface),
      "comparison" => config_value(config, :comparison, ""),
      "value" => InterfaceMetrics.threshold_number(config_value(config, :value)) || "",
      "duration_seconds" => InterfaceMetrics.duration_seconds(config_value(config, :duration_seconds)),
      "event_severity" => InterfaceMetrics.event_severity(config),
      "event_message" => config_value(event, :message, ""),
      "alert_threshold" => parse_int(config_value(alert, :threshold)) || 1,
      "alert_window_seconds" => parse_int(config_value(alert, :window_seconds)) || 300,
      "alert_cooldown_seconds" => parse_int(config_value(alert, :cooldown_seconds)) || 300,
      "alert_renotify_seconds" => parse_int(config_value(alert, :renotify_seconds)) || 21_600,
      "alert_severity" => config_value(alert, :severity, "warning"),
      "alert_title" => config_value(alert, :title, ""),
      "alert_description" => config_value(alert, :description, "")
    }
    |> Map.new(fn {key, value} -> {key, if(is_binary(value) or is_number(value), do: value, else: "")} end)
    |> Map.merge(%{
      "enabled" => InterfaceMetrics.enabled_flag?(config_value(config, :enabled), true),
      "alert_enabled" => InterfaceMetrics.enabled_flag?(config_value(alert, :enabled), false)
    })
  end

  # Default to percentage for new traffic thresholds when interface has speed data
  defp current_threshold_type(metric_name, config, interface) do
    default =
      if config == %{} and percentage_available?(metric_name, interface),
        do: "percentage",
        else: "absolute"

    if config_value(config, :threshold_type, default) == "percentage", do: "percentage", else: "absolute"
  end

  defp keep_threshold_type(params, metric_name, socket) do
    %{settings: settings, interface: interface} = socket.assigns

    type =
      case params["threshold_type"] do
        "absolute" ->
          "absolute"

        submitted ->
          if submitted == "percentage" and percentage_available?(metric_name, interface),
            do: submitted,
            else: current_threshold_type(metric_name, metric_threshold_config(settings, metric_name), interface)
      end

    Map.put(params, "threshold_type", type)
  end

  defp percentage_available?(metric_name, interface),
    do: InterfaceMetrics.octet_counter?(metric_name) and has_interface_speed?(interface)

  defp invalid_percentage?(metric_name, threshold_type),
    do: threshold_type == "percentage" and not InterfaceMetrics.octet_counter?(metric_name)

  defp has_interface_speed?(interface), do: is_number(InterfaceMetrics.link_speed_bps(interface))

  defp edited_metric_config(params, metric_name, stored, interface) do
    [shown, edited] =
      for values <- [metric_form_values(metric_name, stored, interface), params] do
        values
        |> Map.new(fn {key, value} -> {key, value |> to_string() |> String.replace(["\r", "\n"], "")} end)
        |> build_metric_config()
      end

    cond do
      edited == shown -> stored
      stored == %{} -> edited
      edited["severity"] == shown["severity"] -> apply_edits(stored, shown, edited)
      true -> stored |> apply_edits(shown, edited) |> Map.update!("event", &Map.delete(&1, "severity_id"))
    end
  end

  defp apply_edits(stored, shown, edited) do
    for key <- Map.keys(Map.merge(shown, edited)), shown[key] != edited[key], reduce: stored do
      config ->
        case edited[key] do
          nil -> Map.delete(config, key)
          %{} = nested -> Map.put(config, key, config |> settings_map_value(key) |> apply_edits(shown[key], nested))
          value -> Map.put(config, key, value)
        end
    end
  end

  defp build_metric_config(params) do
    event = %{}
    event = maybe_put(event, "severity", blank_to_nil(params["event_severity"]))
    event = maybe_put(event, "message", blank_to_nil(params["event_message"]))

    alert = %{
      "enabled" => param_bool(params["alert_enabled"], false),
      "threshold" => parse_int(params["alert_threshold"]) || 1,
      "window_seconds" => parse_int(params["alert_window_seconds"]) || 300,
      "cooldown_seconds" => parse_int(params["alert_cooldown_seconds"]) || 300,
      "renotify_seconds" => parse_int(params["alert_renotify_seconds"]) || 21_600,
      "severity" => blank_to_nil(params["alert_severity"]),
      "title" => blank_to_nil(params["alert_title"]),
      "description" => blank_to_nil(params["alert_description"])
    }

    %{
      "enabled" => param_bool(params["enabled"], true),
      "threshold_type" => params["threshold_type"],
      "comparison" => blank_to_nil(params["comparison"]),
      "value" => InterfaceMetrics.threshold_number(params["value"]),
      "duration_seconds" => InterfaceMetrics.duration_seconds(params["duration_seconds"]),
      "severity" => blank_to_nil(params["event_severity"]),
      "event" => compact_map(event),
      "alert" => compact_map(alert)
    }
  end

  defp config_value(config, key, default \\ nil)

  defp config_value(config, key, default) when is_map(config) do
    Enum.find([Map.get(config, key), Map.get(config, Atom.to_string(key))], default, &(not is_nil(&1)))
  end

  defp config_value(_, _key, default), do: default

  defp param_bool(nil, default), do: default
  defp param_bool("true", _default), do: true
  defp param_bool("on", _default), do: true
  defp param_bool(true, _default), do: true
  defp param_bool(false, _default), do: false
  defp param_bool("false", _default), do: false
  defp param_bool(_value, default), do: default

  defp parse_int(nil), do: nil
  defp parse_int(""), do: nil

  defp parse_int(value) when is_binary(value) do
    case Integer.parse(value) do
      {int, ""} -> int
      _ -> nil
    end
  end

  defp parse_int(value) when is_integer(value), do: value
  defp parse_int(_), do: nil

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp blank_to_nil(nil), do: nil
  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  defp compact_map(map) do
    map
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  # Group form helpers
  defp new_group_form_values do
    %{
      "id" => "",
      "name" => "",
      "metrics" => []
    }
  end

  # Threshold type UI helpers
  defp threshold_value_label("percentage"), do: "Threshold (%)"
  defp threshold_value_label(_), do: "Threshold Value"

  defp threshold_placeholder("%"), do: "e.g., 80"
  defp threshold_placeholder("B/s"), do: "e.g., 10000000"
  defp threshold_placeholder(_), do: "e.g., 100"

  defp threshold_unit("percentage", _metric_name), do: "%"

  defp threshold_unit(_threshold_type, metric_name) do
    case Metrics.unit_for_series(metric_name, %{}, :rate) do
      :bytes_per_sec -> "B/s"
      :count_per_sec -> "packets/s"
      :errors_per_sec -> "errors/s"
      _ -> "/s"
    end
  end

  # Available metrics helpers
  defp metric_display_name(metric) when is_map(metric) do
    name = Map.get(metric, "name") || Map.get(metric, :name) || "Unknown"
    name |> SnmpMetricNames.base_name() |> Metrics.humanize_series_name()
  end

  defp metric_display_name(_), do: "Unknown"

  defp metric_raw_name(metric) when is_map(metric) do
    Map.get(metric, "name") || Map.get(metric, :name) || "Unknown"
  end

  defp metric_raw_name(_), do: "Unknown"

  defp metric_supports_64bit?(metric) when is_map(metric) do
    Map.get(metric, "supports_64bit") || Map.get(metric, :supports_64bit) || false
  end

  defp metric_supports_64bit?(_), do: false

  defp metric_category_icon(metric) when is_map(metric) do
    category = Map.get(metric, "category") || Map.get(metric, :category) || "unknown"

    case category do
      "traffic" -> "hero-arrow-trending-up"
      "errors" -> "hero-exclamation-triangle"
      "packets" -> "hero-cube"
      "environmental" -> "hero-cpu-chip"
      "status" -> "hero-signal"
      _ -> "hero-chart-bar"
    end
  end

  defp metric_category_icon(_), do: "hero-chart-bar"

  defp metric_category_label(metric) when is_map(metric) do
    category = Map.get(metric, "category") || Map.get(metric, :category) || "unknown"

    case category do
      "traffic" -> "Traffic"
      "errors" -> "Errors"
      "packets" -> "Packets"
      "environmental" -> "Environmental"
      "status" -> "Status"
      _ -> "Metric"
    end
  end

  defp metric_category_label(_), do: "Metric"

  defp metric_selected?(metric, selected_metrics) when is_map(metric) do
    metric_name = metric_raw_name(metric)
    metric_name != "Unknown" and metric_name in selected_metrics
  end

  defp metric_selected?(_metric, _selected_metrics), do: false
end
