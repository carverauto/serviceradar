defmodule ServiceRadarWebNGWeb.InterfaceLive.Show.Edits do
  @moduledoc false

  import Phoenix.Component, only: [assign: 3, to_form: 2]
  import Phoenix.LiveView, only: [put_flash: 3]
  import ServiceRadarWebNGWeb.InterfaceLive.MetricThresholdForm
  import ServiceRadarWebNGWeb.InterfaceLive.Show.Data
  import ServiceRadarWebNGWeb.InterfaceLive.Show.Presentation
  import ServiceRadarWebNGWeb.InterfaceLive.Show.Settings

  alias Ash.Error.Changes.InvalidAttribute
  alias ServiceRadar.Inventory.InterfaceMetrics
  alias ServiceRadar.Inventory.InterfaceSettings
  alias ServiceRadarWebNG.Gnmi.DeviceCollection
  alias ServiceRadarWebNGWeb.DeviceLive.InterfaceData
  alias ServiceRadarWebNGWeb.InterfaceLive.MetricsQuery
  alias ServiceRadarWebNGWeb.InterfaceLive.MetricThresholdForm

  @metric_changed "This metric changed after this form was opened. Review the current values below, then save again."

  def handle_update_event("toggle_gnmi_interface_enabled", _params, socket) do
    %{current_scope: scope, device_uid: device_uid, interface_uid: interface_uid, settings: settings} = socket.assigns
    currently_enabled? = gnmi_interface_enabled?(settings)
    next_enabled? = not currently_enabled?

    case DeviceCollection.update_interface(
           scope,
           device_uid,
           interface_uid,
           %{"enabled" => next_enabled?},
           known_interface_uids: [interface_uid]
         ) do
      {:ok, view} ->
        {:ok, updated} = reload_settings(socket)

        {:noreply,
         updated
         |> assign(:gnmi_interface_scope_mode, view.interface_scope_mode)
         |> refresh_interface_metrics(updated.assigns.settings)
         |> put_flash(
           :info,
           if(next_enabled?,
             do: "gNMI collection enabled for this interface",
             else: "gNMI collection disabled for this interface"
           )
         )}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, metrics_save_error(reason, "Failed to update gNMI collection."))}
    end
  end

  def handle_update_event("toggle_gnmi_counter", %{"counter" => counter}, socket) do
    %{current_scope: scope, device_uid: device_uid, interface_uid: interface_uid, settings: settings} = socket.assigns
    current_counters = gnmi_selected_counters(settings)

    updated_counters =
      if counter in current_counters and gnmi_interface_enabled?(settings) do
        List.delete(current_counters, counter)
      else
        Enum.uniq(current_counters ++ [counter])
      end

    params =
      if updated_counters == [] do
        %{"enabled" => false, "counters" => []}
      else
        %{"enabled" => true, "counters" => updated_counters}
      end

    case DeviceCollection.update_interface(
           scope,
           device_uid,
           interface_uid,
           params,
           known_interface_uids: [interface_uid]
         ) do
      {:ok, view} ->
        {:ok, updated} = reload_settings(socket)

        {:noreply,
         updated
         |> assign(:gnmi_interface_scope_mode, view.interface_scope_mode)
         |> refresh_interface_metrics(updated.assigns.settings)
         |> put_flash(:info, "gNMI counters updated")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, metrics_save_error(reason, "Failed to update gNMI counters."))}
    end
  end

  def handle_update_event("toggle_metric", %{"metric" => metric_name}, socket) do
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

  def handle_update_event("toggle_favorite", _params, socket) do
    device_uid = socket.assigns.device_uid
    interface_uid = socket.assigns.interface_uid
    scope = socket.assigns.current_scope
    current_settings = socket.assigns.settings
    current_favorited = settings_value(current_settings, :favorited)

    case InterfaceData.upsert_favorite_setting(
           scope,
           device_uid,
           interface_uid,
           not current_favorited,
           socket.assigns.metric_source
         ) do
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

  def handle_update_event("save_egress_settings", %{"egress" => params}, socket) do
    save_egress_settings(socket, socket.assigns.current_scope, params)
  end

  def handle_update_event("open_metric_modal", %{"metric" => metric_name}, socket) do
    if metric_name == "Unknown" or socket.assigns.metric_source == :sysmon do
      {:noreply, socket}
    else
      {:noreply, MetricThresholdForm.open(socket, metric_name)}
    end
  end

  def handle_update_event("save_metric_settings", _params, %{assigns: %{metric_source: :sysmon}} = socket),
    do: {:noreply, socket}

  def handle_update_event("save_metric_settings", %{"metric" => params}, socket) do
    metric_name = params["name"] || params["metric"]

    if is_nil(metric_name) or metric_name == "" do
      {:noreply, put_flash(socket, :error, "Metric name is required")}
    else
      with {:ok, params} <- MetricThresholdForm.submitted_numbers(params),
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
           |> MetricThresholdForm.open(metric_name)
           |> put_flash(:error, @metric_changed)}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, metrics_save_error(reason, "Failed to save metric settings."))}
      end
    end
  end

  def handle_update_event("open_group_modal", params, socket) do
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

  def handle_update_event("save_group", %{"group" => params}, socket) do
    group_name = String.trim(params["name"] || "")

    if group_name == "" do
      {:noreply, put_flash(socket, :error, "Group name is required")}
    else
      save_group_with_name(socket, params, group_name)
    end
  end

  def handle_update_event("delete_group", %{"group_id" => group_id}, socket) do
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

  defp save_metric_settings(socket, params, metric_name) do
    %{settings: settings, interface: interface} = socket.assigns
    stored = MetricThresholdForm.threshold_config(settings, metric_name)

    config =
      params
      |> MetricThresholdForm.keep_threshold_type(metric_name, socket)
      |> edited_metric_config(metric_name, stored, interface)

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

    opts =
      case Map.get(socket.assigns, :metrics_time_range) do
        range when is_binary(range) and range != "" -> [time_range: range]
        _ -> []
      end

    socket
    |> assign(:settings, settings)
    |> assign(:metrics, load_interface_metrics(srql, uid, interface, settings, scope, opts))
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

  defp update_or_create_group(_groups, nil, group_id, _group_name, _metrics) when is_binary(group_id) and group_id != "",
    do: {:error, :group_not_found}

  defp update_or_create_group(groups, nil, _group_id, group_name, metrics) do
    new_group = %{
      "id" => Ash.UUIDv7.generate(),
      "name" => group_name,
      "metrics" => metrics
    }

    {:ok, groups ++ [new_group]}
  end

  # Interface settings helpers
  defp upsert_interface_setting(_scope, nil, _interface_uid, _attrs, _opts), do: {:error, :no_device}
  defp upsert_interface_setting(_scope, _device_uid, nil, _attrs, _opts), do: {:error, :no_interface}

  defp upsert_interface_setting(scope, device_uid, interface_uid, attrs, opts) do
    InterfaceSettings.upsert(device_uid, interface_uid, attrs, scope: scope, context: Map.new(opts))
  end

  defp gnmi_interface_enabled?(nil), do: true
  defp gnmi_interface_enabled?(settings), do: Map.get(settings, :metrics_enabled) != false

  defp gnmi_selected_counters(nil), do: DeviceCollection.default_counters()

  defp gnmi_selected_counters(settings) do
    case DeviceCollection.normalize_counters(Map.get(settings, :metrics_selected) || []) do
      {:ok, []} ->
        if gnmi_interface_enabled?(settings), do: DeviceCollection.default_counters(), else: []

      {:ok, list} ->
        list

      _ ->
        DeviceCollection.default_counters()
    end
  end

  defp reload_settings(socket) do
    %{current_scope: scope, device_uid: device_uid, interface_uid: interface_uid} = socket.assigns

    with {:ok, settings} <-
           InterfaceSettings.get_by_interface(device_uid, interface_uid, scope: scope, not_found_error?: false),
         do: {:ok, assign(socket, :settings, settings)}
  end

  defp upsert_chart_settings(%{assigns: assigns}, attrs) do
    upsert_interface_setting(
      assigns.current_scope,
      assigns.device_uid,
      assigns.interface_uid,
      attrs,
      metric_source: assigns.metric_source
    )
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

  # Group form helpers
  defp new_group_form_values do
    %{
      "id" => "",
      "name" => "",
      "metrics" => []
    }
  end
end
