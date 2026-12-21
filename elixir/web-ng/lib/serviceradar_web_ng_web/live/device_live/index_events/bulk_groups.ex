defmodule ServiceRadarWebNGWeb.DeviceLive.IndexEvents.BulkGroups do
  @moduledoc """
  Bulk device group membership from the device list: add the selected devices
  to a group, or remove them from it.

  Gated by the fleet-wide `devices.groups.assign` permission, which no device
  group grant can confer. The core action re-checks it.
  """
  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadarWebNG.DeviceGroups
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.DeviceLive.IndexEvents.Selection

  @permission "devices.groups.assign"

  def default_form, do: to_form(%{"group_id" => "", "mode" => "add"}, as: :groups)

  def handle_event("open_bulk_groups_modal", _params, socket) do
    scope = socket.assigns.current_scope

    with true <- RBAC.can?(scope, @permission),
         :ok <- Selection.validate_device_selection(socket),
         {:ok, groups} <- DeviceGroups.list_tree(scope) do
      {:noreply,
       socket
       |> assign(:show_bulk_groups_modal, true)
       |> assign(:bulk_groups_options, DeviceGroups.options(groups))
       |> assign(:bulk_groups_form, default_form())}
    else
      false ->
        {:noreply, put_flash(socket, :error, "You are not authorized to assign device groups")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, error_message(reason))}
    end
  end

  def handle_event("close_bulk_groups_modal", _params, socket) do
    {:noreply, close(socket)}
  end

  def handle_event("apply_bulk_groups", %{"groups" => params}, socket) do
    scope = socket.assigns.current_scope

    with true <- RBAC.can?(scope, @permission),
         {:ok, group_id} <- chosen_group(params),
         :ok <- Selection.validate_device_selection(socket),
         {:ok, [_ | _] = uids} <- Selection.selected_uids(socket),
         {:ok, result} <- assign_groups(scope, uids, group_id, Map.get(params, "mode")) do
      {:noreply,
       socket
       |> close()
       |> assign(:selected_devices, MapSet.new())
       |> assign(:select_all_matching, false)
       |> assign(:total_matching_count, nil)
       |> put_flash(:info, summary(result))}
    else
      false ->
        {:noreply, put_flash(socket, :error, "You are not authorized to assign device groups")}

      {:ok, []} ->
        {:noreply, put_flash(socket, :error, "Select at least one device first.")}

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:bulk_groups_form, to_form(params, as: :groups))
         |> put_flash(:error, error_message(reason))}
    end
  end

  defp chosen_group(%{"group_id" => id}) when is_binary(id) and id != "", do: {:ok, id}
  defp chosen_group(_params), do: {:error, "Choose a device group."}

  defp assign_groups(scope, uids, group_id, "add"), do: DeviceGroups.assign(scope, uids, [group_id], [])

  defp assign_groups(scope, uids, group_id, "remove"), do: DeviceGroups.assign(scope, uids, [], [group_id])

  defp assign_groups(_scope, _uids, _group_id, _mode), do: {:error, "Choose add or remove."}

  defp summary(%{added: added, removed: removed}) do
    "Device groups updated: #{added} membership(s) added, #{removed} removed"
  end

  defp error_message(:permission_revoked), do: "You are not authorized to assign device groups"
  defp error_message(reason) when is_binary(reason), do: reason
  defp error_message(%{__exception__: true} = error), do: Exception.message(error)
  defp error_message(reason), do: inspect(reason)

  defp close(socket) do
    socket
    |> assign(:show_bulk_groups_modal, false)
    |> assign(:bulk_groups_form, default_form())
  end
end
