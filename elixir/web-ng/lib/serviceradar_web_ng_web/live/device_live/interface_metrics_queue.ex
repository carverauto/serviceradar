defmodule ServiceRadarWebNGWeb.DeviceLive.InterfaceMetricsQueue do
  @moduledoc false

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [put_flash: 3]

  alias ServiceRadarWebNGWeb.DeviceLive.InterfaceData

  @metrics_flush_delay_ms 150
  @settings_unread "Interface settings could not be loaded. Reload the page to change metrics."

  # This module only tracks the optimistic UI state. InterfaceRuntime checks
  # current authority before queuing a change and again before saving it.
  def toggle(socket, uid) do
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
    before_save = Map.get(socket.assigns, :interface_metrics_before_save) || enabled
    pending = Map.put(pending, uid, {enable?, source})

    enabled =
      if enable? do
        MapSet.put(enabled, uid)
      else
        MapSet.delete(enabled, uid)
      end

    socket
    |> assign(:metrics_enabled_interfaces, enabled)
    |> assign(:interface_metrics_before_save, before_save)
    |> assign(:interface_metrics_pending, pending)
    |> assign(:interface_metrics_busy, true)
    |> put_interface_metrics_flag(uid, enable?)
    |> schedule_metrics_flush()
  end

  def clear(socket) do
    cancel_timer(socket)

    socket
    |> assign(:interface_metrics_before_save, nil)
    |> assign(:interface_metrics_pending, %{})
    |> assign(:interface_metrics_flush_token, nil)
    |> assign(:interface_metrics_flush_timer, nil)
    |> assign(:interface_metrics_busy, false)
  end

  def discard(%{assigns: %{interface_metrics_before_save: %MapSet{} = enabled}} = socket) do
    pending = socket.assigns.interface_metrics_pending

    rows =
      Enum.map(socket.assigns.network_interfaces, fn row ->
        uid = row["interface_uid"]

        if Map.has_key?(pending, uid) do
          Map.put(row, "metrics_enabled", MapSet.member?(enabled, uid))
        else
          row
        end
      end)

    socket
    |> assign(:metrics_enabled_interfaces, enabled)
    |> assign(:network_interfaces, rows)
    |> clear()
  end

  def discard(socket), do: clear(socket)

  defp cancel_timer(socket) do
    case Map.get(socket.assigns, :interface_metrics_flush_timer) do
      timer when is_reference(timer) -> Process.cancel_timer(timer)
      _ -> :ok
    end
  end

  defp schedule_metrics_flush(socket) do
    cancel_timer(socket)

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
end
