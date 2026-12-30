defmodule ServiceRadarWebNGWeb.DeviceLive.InterfaceRuntime do
  @moduledoc false

  import Phoenix.Component, only: [assign: 3, to_form: 2]
  import Phoenix.LiveView, only: [put_flash: 3]

  alias ServiceRadarWebNG.Gnmi.DeviceCollection
  alias ServiceRadarWebNGWeb.DeviceLive.DeviceTabRuntime
  alias ServiceRadarWebNGWeb.DeviceLive.InterfaceData
  alias ServiceRadarWebNGWeb.DeviceLive.InterfaceMetricsQueue
  alias ServiceRadarWebNGWeb.DeviceLive.NorthboundInterfaceRuntime
  alias ServiceRadarWebNGWeb.InterfaceLive.MetricsQuery
  alias ServiceRadarWebNGWeb.InterfaceLive.SettingsAuth

  @settings_unread "Interface settings could not be loaded. Reload the page to change metrics."

  def toggle_select(socket, uid) do
    selected = socket.assigns.selected_interfaces

    updated =
      if MapSet.member?(selected, uid) do
        MapSet.delete(selected, uid)
      else
        MapSet.put(selected, uid)
      end

    assign(socket, :selected_interfaces, updated)
  end

  def toggle_select_all(socket) do
    interfaces = socket.assigns.network_interfaces
    selected = socket.assigns.selected_interfaces

    all_uids =
      interfaces |> Enum.map(&Map.get(&1, "interface_uid")) |> Enum.filter(& &1) |> MapSet.new()

    updated =
      if MapSet.size(selected) == MapSet.size(all_uids) and MapSet.equal?(selected, all_uids) do
        MapSet.new()
      else
        all_uids
      end

    assign(socket, :selected_interfaces, updated)
  end

  def clear_selection(socket) do
    assign(socket, :selected_interfaces, MapSet.new())
  end

  def run_action_for_selection(socket) do
    cond do
      not NorthboundInterfaceRuntime.can_launch?(socket.assigns.current_scope) ->
        put_flash(socket, :error, NorthboundInterfaceRuntime.launch_permission_error())

      MapSet.size(socket.assigns.selected_interfaces) == 0 ->
        put_flash(socket, :error, "Select at least one interface before running an action.")

      socket.assigns.northbound_interface_actions == [] ->
        put_flash(socket, :error, "No launchable interface action integrations are configured.")

      true ->
        action = List.first(socket.assigns.northbound_interface_actions)
        NorthboundInterfaceRuntime.open_modal(socket, action)
    end
  end

  def open_bulk_edit(socket) do
    with_update(socket, fn socket ->
      socket
      |> assign(:show_interfaces_bulk_edit, true)
      |> assign(:interfaces_bulk_edit_sources, InterfaceData.metric_sources(socket.assigns.network_interfaces))
    end)
  end

  def close_bulk_edit(socket) do
    socket
    |> assign(:show_interfaces_bulk_edit, false)
    |> assign(:interfaces_bulk_edit_form, to_form(%{"action" => "favorite"}, as: :bulk))
  end

  def apply_bulk_edit(socket, params, srql_module) do
    with_update(socket, fn socket ->
      if params["action"] in ["enable_metrics", "disable_metrics"] and
           InterfaceData.settings_unread?(socket.assigns.network_interfaces) do
        socket
        |> assign(:show_interfaces_bulk_edit, false)
        |> put_flash(:error, @settings_unread)
      else
        save_bulk_edit(socket, params, srql_module)
      end
    end)
  end

  defp save_bulk_edit(socket, params, srql_module) do
    scope = socket.assigns.current_scope
    selected = socket.assigns.selected_interfaces
    device_uid = socket.assigns.device_uid
    action = Map.get(params, "action", "favorite")

    {socket, success_count, action_label} =
      case action do
        "favorite" ->
          {count, new_favorites} =
            InterfaceData.bulk_update_favorites(
              scope,
              device_uid,
              selected,
              true,
              socket.assigns.favorited_interfaces,
              socket.assigns.interfaces_bulk_edit_sources
            )

          {assign(socket, :favorited_interfaces, new_favorites), count, "added to favorites"}

        "unfavorite" ->
          {count, new_favorites} =
            InterfaceData.bulk_update_favorites(
              scope,
              device_uid,
              selected,
              false,
              socket.assigns.favorited_interfaces,
              socket.assigns.interfaces_bulk_edit_sources
            )

          {assign(socket, :favorited_interfaces, new_favorites), count, "removed from favorites"}

        "enable_metrics" ->
          {socket, count, skipped} = bulk_update_metrics(socket, true)
          {socket, count, "enabled for metrics collection" <> skipped}

        "disable_metrics" ->
          {socket, count, skipped} = bulk_update_metrics(socket, false)
          {socket, count, "disabled for metrics collection" <> skipped}

        "add_tags" ->
          tags_string = Map.get(params, "tags", "")
          tags = InterfaceData.parse_tags(tags_string)

          if tags == [] do
            {socket, 0, "tagged (no tags provided)"}
          else
            count = InterfaceData.bulk_update_tags(scope, device_uid, selected, tags)
            {socket, count, "tagged with: #{Enum.join(tags, ", ")}"}
          end

        "mark_internet_egress" ->
          count = InterfaceData.bulk_update_internet_egress(scope, device_uid, selected, true)
          {socket, count, "marked as Internet egress"}

        "clear_internet_egress" ->
          count = InterfaceData.bulk_update_internet_egress(scope, device_uid, selected, false)
          {socket, count, "cleared from Internet egress"}

        _ ->
          {socket, 0, "updated"}
      end

    socket
    |> assign(:show_interfaces_bulk_edit, false)
    |> assign(:selected_interfaces, MapSet.new())
    |> assign(:interfaces_bulk_edit_form, to_form(%{"action" => "favorite"}, as: :bulk))
    |> reload_settings_and_metrics(srql_module)
    |> put_flash(:info, "#{success_count} interface(s) #{action_label}")
  end

  defp bulk_update_metrics(socket, enable?) do
    selected = socket.assigns.selected_interfaces
    editable = InterfaceData.metrics_editable_uids(socket.assigns.network_interfaces, enable?)
    {editable, skipped} = Enum.split_with(selected, &MapSet.member?(editable, &1))
    sources = socket.assigns.interfaces_bulk_edit_sources
    {gnmi_uids, other_uids} = Enum.split_with(editable, &(Map.get(sources, &1) == :gnmi))

    other_count =
      if other_uids == [] do
        0
      else
        InterfaceData.bulk_update_metrics(
          socket.assigns.current_scope,
          socket.assigns.device_uid,
          other_uids,
          enable?,
          sources
        )
      end

    {socket, gnmi_count} =
      save_gnmi_bulk(socket, gnmi_uids, enable?)

    note = if skipped == [], do: "", else: ". #{length(skipped)} skipped: run interface discovery first."
    {socket, other_count + gnmi_count, note}
  end

  defp save_gnmi_bulk(socket, [], _enable?), do: {socket, 0}

  defp save_gnmi_bulk(socket, gnmi_uids, enable?) do
    known_gnmi_uids = known_gnmi_interface_uids(socket.assigns.network_interfaces)

    case DeviceCollection.bulk_update_interfaces(
           socket.assigns.current_scope,
           socket.assigns.device_uid,
           gnmi_uids,
           %{"enabled" => enable?},
           known_interface_uids: known_gnmi_uids
         ) do
      {:ok, _view} ->
        {refresh_gnmi_context(socket), length(gnmi_uids)}

      {:error, _reason} ->
        {socket, 0}
    end
  end

  defp known_gnmi_interface_uids(interfaces) do
    for iface <- List.wrap(interfaces),
        MetricsQuery.gnmi?(iface),
        uid = Map.get(iface, "interface_uid"),
        is_binary(uid) and uid != "",
        do: uid
  end

  defp refresh_gnmi_context(socket) do
    ctx =
      InterfaceData.load_gnmi_context(
        socket.assigns.current_scope,
        socket.assigns.device_uid,
        socket.assigns[:device_row]
      )

    assign(socket, :gnmi_context, ctx)
  end

  def toggle_favorite(socket, uid, srql_module) do
    with_update(socket, &save_favorite(&1, uid, srql_module))
  end

  defp save_favorite(socket, uid, srql_module) do
    favorited = socket.assigns.favorited_interfaces
    device_uid = socket.assigns.device_uid
    scope = socket.assigns.current_scope
    new_favorite_state = not MapSet.member?(favorited, uid)
    source = socket.assigns.network_interfaces |> InterfaceData.metric_sources() |> Map.get(uid)

    case InterfaceData.upsert_favorite_setting(scope, device_uid, uid, new_favorite_state, source) do
      {:ok, _setting} ->
        reload_settings_and_metrics(socket, srql_module)

      {:error, _reason} ->
        put_flash(socket, :error, "Failed to update favorite status")
    end
  end

  def toggle_metrics(socket, uid, _srql_module) when is_binary(uid) do
    with_update(socket, &InterfaceMetricsQueue.toggle(&1, uid))
  end

  def flush_interface_metrics(socket, token, srql_module) do
    pending = Map.get(socket.assigns, :interface_metrics_pending, %{})

    cond do
      not is_reference(token) or Map.get(socket.assigns, :interface_metrics_flush_token) != token ->
        socket

      map_size(pending) == 0 ->
        InterfaceMetricsQueue.clear(socket)

      true ->
        with_update(socket, &save_metrics(&1, pending, srql_module))
    end
  end

  defp save_metrics(socket, pending, srql_module) do
    rows = for {uid, {enable?, source}} <- pending, do: {uid, enable?, source}
    {gnmi_rows, other_rows} = Enum.split_with(rows, fn {_uid, _enable?, source} -> source == :gnmi end)

    other_count =
      if other_rows == [] do
        0
      else
        InterfaceData.persist_metrics_rows(socket.assigns.current_scope, socket.assigns.device_uid, other_rows)
      end

    {socket, gnmi_count} =
      gnmi_rows
      |> Enum.group_by(fn {_uid, enable?, _source} -> enable? end, fn {uid, _enable?, _source} -> uid end)
      |> Enum.reduce({socket, 0}, fn {enable?, uids}, {acc_socket, acc_count} ->
        {updated_socket, saved} = save_gnmi_bulk(acc_socket, uids, enable?)
        {updated_socket, acc_count + saved}
      end)

    count = other_count + gnmi_count

    # Clear optimistic flags before reloading so a rejected update for an
    # interface with no settings row cannot leave collection looking enabled.
    interfaces =
      Enum.map(socket.assigns.network_interfaces, fn row ->
        if Map.has_key?(pending, row["interface_uid"]), do: Map.put(row, "metrics_enabled", false), else: row
      end)

    socket =
      socket
      |> assign(:network_interfaces, interfaces)
      |> InterfaceMetricsQueue.clear()
      |> reload_settings_and_metrics(srql_module)

    if count == 0 do
      put_flash(
        socket,
        :error,
        "Failed to update metrics collection. Reload the page, or open the interface to change its metrics."
      )
    else
      put_flash(socket, :info, metrics_saved_message(rows, count))
    end
  end

  defp with_update(socket, action) do
    case SettingsAuth.authorize_update(socket) do
      {:ok, socket} -> action.(socket)
      {:error, socket} -> deny_update(socket)
    end
  end

  defp deny_update(socket) do
    socket
    |> InterfaceMetricsQueue.discard()
    |> assign(:show_interfaces_bulk_edit, false)
    |> put_flash(:error, SettingsAuth.denied_message())
  end

  defp metrics_saved_message([{_uid, true, _source}], _count), do: "Interface metrics enabled"

  defp metrics_saved_message([{_uid, false, _source}], _count), do: "Interface metrics disabled"

  defp metrics_saved_message(_rows, count), do: "#{count} interface metric change(s) saved"

  def enable_favorited_metrics(socket, srql_module) do
    with_update(socket, &save_favorited_metrics(&1, srql_module))
  end

  defp save_favorited_metrics(socket, srql_module) do
    favorited = socket.assigns.favorited_interfaces
    interfaces = socket.assigns.network_interfaces

    cond do
      InterfaceData.settings_unread?(interfaces) ->
        put_flash(socket, :error, @settings_unread)

      MapSet.size(favorited) == 0 ->
        put_flash(socket, :error, "Star at least one interface first.")

      true ->
        editable = InterfaceData.metrics_editable_uids(interfaces, true)

        snmp_sources =
          Map.filter(InterfaceData.metric_sources(interfaces), fn {uid, source} ->
            source == :snmp and MapSet.member?(editable, uid)
          end)

        count =
          InterfaceData.bulk_update_metrics(
            socket.assigns.current_scope,
            socket.assigns.device_uid,
            favorited,
            true,
            snmp_sources
          )

        socket
        |> reload_settings_and_metrics(srql_module)
        |> put_flash(:info, "#{count} favorited SNMP interface(s) enabled for metrics")
    end
  end

  defp reload_settings_and_metrics(socket, srql_module) do
    settings =
      InterfaceData.load_interface_settings(
        socket.assigns.current_scope,
        socket.assigns.device_uid
      )

    interfaces = InterfaceData.apply_interface_settings(socket.assigns.network_interfaces, settings.by_uid)

    socket
    |> assign(:favorited_interfaces, settings.favorited)
    |> assign(:metrics_enabled_interfaces, InterfaceData.metrics_enabled_uids(interfaces))
    |> assign(:network_interfaces, interfaces)
    |> DeviceTabRuntime.begin_interface_metrics_refresh(socket.assigns.device_uid, srql_module, force: true)
  end
end
