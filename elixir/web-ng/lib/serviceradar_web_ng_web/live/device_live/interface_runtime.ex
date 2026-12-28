defmodule ServiceRadarWebNGWeb.DeviceLive.InterfaceRuntime do
  @moduledoc false

  import Phoenix.Component, only: [assign: 3, to_form: 2]
  import Phoenix.LiveView, only: [put_flash: 3]

  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.DeviceLive.DeviceTabRuntime
  alias ServiceRadarWebNGWeb.DeviceLive.InterfaceData
  alias ServiceRadarWebNGWeb.DeviceLive.NorthboundInterfaceRuntime

  @metrics_flush_delay_ms 150
  @settings_denied "You do not have permission to update interface settings."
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
    if RBAC.can?(socket.assigns.current_scope, "devices.update") do
      socket
      |> assign(:show_interfaces_bulk_edit, true)
      |> assign(:interfaces_bulk_edit_sources, InterfaceData.metric_sources(socket.assigns.network_interfaces))
    else
      put_flash(socket, :error, @settings_denied)
    end
  end

  def close_bulk_edit(socket) do
    socket
    |> assign(:show_interfaces_bulk_edit, false)
    |> assign(:interfaces_bulk_edit_form, to_form(%{"action" => "favorite"}, as: :bulk))
  end

  def apply_bulk_edit(socket, params, srql_module) do
    if params["action"] in ["enable_metrics", "disable_metrics"] and
         InterfaceData.settings_unread?(socket.assigns.network_interfaces) do
      socket
      |> assign(:show_interfaces_bulk_edit, false)
      |> put_flash(:error, @settings_unread)
    else
      save_bulk_edit(socket, params, srql_module)
    end
  end

  defp save_bulk_edit(socket, params, srql_module) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "devices.update") do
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
                socket.assigns.favorited_interfaces
              )

            {assign(socket, :favorited_interfaces, new_favorites), count, "added to favorites"}

          "unfavorite" ->
            {count, new_favorites} =
              InterfaceData.bulk_update_favorites(
                scope,
                device_uid,
                selected,
                false,
                socket.assigns.favorited_interfaces
              )

            {assign(socket, :favorited_interfaces, new_favorites), count, "removed from favorites"}

          "enable_metrics" ->
            {count, skipped} = bulk_update_metrics(socket, true)
            {socket, count, "enabled for metrics collection" <> skipped}

          "disable_metrics" ->
            {count, skipped} = bulk_update_metrics(socket, false)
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
    else
      socket
      |> assign(:show_interfaces_bulk_edit, false)
      |> put_flash(:error, @settings_denied)
    end
  end

  defp bulk_update_metrics(socket, enable?) do
    selected = socket.assigns.selected_interfaces
    editable = InterfaceData.metrics_editable_uids(socket.assigns.network_interfaces, enable?)
    {editable, skipped} = Enum.split_with(selected, &MapSet.member?(editable, &1))

    count =
      InterfaceData.bulk_update_metrics(
        socket.assigns.current_scope,
        socket.assigns.device_uid,
        editable,
        enable?,
        socket.assigns.interfaces_bulk_edit_sources
      )

    note = if skipped == [], do: "", else: ". #{length(skipped)} skipped: run interface discovery first."
    {count, note}
  end

  def toggle_favorite(socket, uid, srql_module) do
    favorited = socket.assigns.favorited_interfaces
    device_uid = socket.assigns.device_uid
    scope = socket.assigns.current_scope
    new_favorite_state = not MapSet.member?(favorited, uid)

    case InterfaceData.upsert_interface_setting(scope, device_uid, uid, %{favorited: new_favorite_state}) do
      {:ok, _setting} ->
        reload_settings_and_metrics(socket, srql_module)

      {:error, _reason} ->
        put_flash(socket, :error, "Failed to update favorite status")
    end
  end

  def toggle_metrics(socket, uid, _srql_module) when is_binary(uid) do
    if RBAC.can?(socket.assigns.current_scope, "devices.update") do
      toggle_listed_metrics(socket, uid)
    else
      put_flash(socket, :error, @settings_denied)
    end
  end

  defp toggle_listed_metrics(socket, uid) do
    interfaces = socket.assigns.network_interfaces

    case InterfaceData.metric_sources(interfaces) do
      %{^uid => source} ->
        enable? = not MapSet.member?(socket.assigns.metrics_enabled_interfaces, uid)

        cond do
          InterfaceData.settings_unread?(interfaces) ->
            put_flash(socket, :error, @settings_unread)

          not MapSet.member?(InterfaceData.metrics_editable_uids(interfaces, enable?), uid) ->
            put_flash(socket, :error, InterfaceData.discovery_guidance())

          true ->
            queue_metrics_toggle(socket, uid, source, enable?)
        end

      _ ->
        put_flash(socket, :error, "This interface is no longer listed. Reload the page and try again.")
    end
  end

  defp queue_metrics_toggle(socket, uid, source, enable?) do
    enabled = socket.assigns.metrics_enabled_interfaces
    pending = Map.get(socket.assigns, :interface_metrics_pending, %{})
    pending = Map.put(pending, uid, {enable?, source})

    enabled =
      if enable? do
        MapSet.put(enabled, uid)
      else
        MapSet.delete(enabled, uid)
      end

    socket
    |> assign(:metrics_enabled_interfaces, enabled)
    |> assign(:interface_metrics_pending, pending)
    |> assign(:interface_metrics_busy, true)
    |> put_interface_metrics_flag(uid, enable?)
    |> schedule_metrics_flush()
  end

  def flush_interface_metrics(socket, token, srql_module) do
    if Map.get(socket.assigns, :interface_metrics_flush_token) == token do
      pending = Map.get(socket.assigns, :interface_metrics_pending, %{})
      rows = for {uid, {enable?, source}} <- pending, do: {uid, enable?, source}

      count =
        if rows == [] do
          0
        else
          InterfaceData.persist_metrics_rows(
            socket.assigns.current_scope,
            socket.assigns.device_uid,
            rows
          )
        end

      socket =
        socket
        |> assign(:interface_metrics_pending, %{})
        |> assign(:interface_metrics_flush_token, nil)
        |> assign(:interface_metrics_flush_timer, nil)
        |> assign(:interface_metrics_busy, false)
        |> clear_interface_metrics_flags(rows)

      cond do
        rows == [] ->
          socket

        count == 0 ->
          socket
          |> reload_settings_and_metrics(srql_module)
          |> put_flash(
            :error,
            "Failed to update metrics collection. Reload the page, or open the interface to change its metrics."
          )

        true ->
          socket
          |> reload_settings_and_metrics(srql_module)
          |> put_flash(:info, metrics_saved_message(rows, count))
      end
    else
      socket
    end
  end

  defp schedule_metrics_flush(socket) do
    case Map.get(socket.assigns, :interface_metrics_flush_timer) do
      timer when is_reference(timer) -> Process.cancel_timer(timer)
      _ -> :ok
    end

    token = make_ref()

    timer =
      Process.send_after(self(), {:flush_interface_metrics, token}, @metrics_flush_delay_ms)

    socket
    |> assign(:interface_metrics_flush_token, token)
    |> assign(:interface_metrics_flush_timer, timer)
  end

  defp put_interface_metrics_flag(socket, uid, enable?) do
    interfaces =
      socket.assigns
      |> Map.get(:network_interfaces, [])
      |> Enum.map(fn iface ->
        if Map.get(iface, "interface_uid") == uid do
          Map.put(iface, "metrics_enabled", enable?)
        else
          iface
        end
      end)

    assign(socket, :network_interfaces, interfaces)
  end

  # An interface without a settings row is off, so a rejected toggle must not keep
  # its optimistic flag. Reloading the settings restores every saved state.
  defp clear_interface_metrics_flags(socket, rows) do
    Enum.reduce(rows, socket, fn {uid, _enable?, _source}, socket ->
      put_interface_metrics_flag(socket, uid, false)
    end)
  end

  defp metrics_saved_message([{_uid, true, _source}], _count), do: "Interface metrics enabled"

  defp metrics_saved_message([{_uid, false, _source}], _count), do: "Interface metrics disabled"

  defp metrics_saved_message(_rows, count), do: "#{count} interface metric change(s) saved"

  def enable_favorited_metrics(socket, srql_module) do
    favorited = socket.assigns.favorited_interfaces
    interfaces = socket.assigns.network_interfaces

    cond do
      not RBAC.can?(socket.assigns.current_scope, "devices.update") ->
        put_flash(socket, :error, @settings_denied)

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
