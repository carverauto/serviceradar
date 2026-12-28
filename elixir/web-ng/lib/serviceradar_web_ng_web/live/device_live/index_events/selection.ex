defmodule ServiceRadarWebNGWeb.DeviceLive.IndexEvents.Selection do
  @moduledoc false
  use ServiceRadarWebNGWeb, :live_view

  import ServiceRadarWebNGWeb.DeviceLive.IndexView.Rows, only: [has_any_filter?: 1]

  alias ServiceRadar.Inventory.Device
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.DeviceLive.AnsiblePanelRuntime
  alias ServiceRadarWebNGWeb.DeviceLive.IndexData
  alias ServiceRadarWebNGWeb.DeviceLive.IndexEvents.Helpers

  require Ash.Query

  @query_changed "The device list changed since these devices were selected. Select them again."
  @awx_only_error "Only devices discovered or imported from AWX / Ansible can run playbooks."
  @awx_verification_failed "Unable to verify selected devices for playbook launch."

  def handle_event("toggle_device_select", %{"uid" => uid}, socket) do
    selected = socket.assigns.selected_devices

    updated =
      if MapSet.member?(selected, uid) do
        MapSet.delete(selected, uid)
      else
        MapSet.put(selected, uid)
      end

    {:noreply,
     socket
     |> reset_selection()
     |> assign(:selected_devices, updated)}
  end

  def handle_event("toggle_select_all", _params, socket) do
    devices = socket.assigns.devices
    selected = socket.assigns.selected_devices

    device_uids =
      devices
      |> Enum.filter(&is_map/1)
      |> Enum.map(fn row -> Map.get(row, "uid") || Map.get(row, "id") end)
      |> Enum.filter(&is_binary/1)
      |> MapSet.new()

    updated =
      if MapSet.subset?(device_uids, selected) do
        MapSet.difference(selected, device_uids)
      else
        MapSet.union(selected, device_uids)
      end

    {:noreply,
     socket
     |> reset_selection()
     |> assign(:selected_devices, updated)}
  end

  def handle_event("clear_selection", _params, socket) do
    {:noreply, reset_selection(socket)}
  end

  def handle_event("launch_ansible_for_selection", _params, socket) do
    cond do
      not RBAC.can?(socket.assigns.current_scope, "ansible.runs.launch") ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "You are not authorized to launch Ansible playbooks."
         )}

      socket.assigns.select_all_matching ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Choose specific devices before launching an Ansible playbook."
         )}

      true ->
        case validate_device_selection(socket) do
          {:error, message} ->
            {:noreply, put_flash(socket, :error, message)}

          :ok ->
            with {:ok, uids} <- selected_uids(socket),
                 :ok <- verify_awx_managed_selection(socket, uids) do
              device_uids = uids |> Enum.sort() |> Enum.join(",")

              {:noreply,
               push_navigate(
                 socket,
                 to: ~p"/ansible/launch?#{%{devices: device_uids}}"
               )}
            else
              {:error, message} when is_binary(message) ->
                {:noreply, put_flash(socket, :error, message)}

              {:error, reason} ->
                {:noreply, put_flash(socket, :error, Helpers.format_transaction_error(reason))}
            end
        end
    end
  end

  def handle_event("open_bulk_edit_modal", _params, socket) do
    if RBAC.can?(socket.assigns.current_scope, "devices.bulk_edit") do
      {:noreply,
       socket
       |> assign(:show_bulk_edit_modal, true)
       |> assign_bulk_state_defaults()}
    else
      {:noreply, put_flash(socket, :error, "You are not authorized to bulk edit devices")}
    end
  end

  def handle_event("open_bulk_delete_modal", _params, socket) do
    if RBAC.can?(socket.assigns.current_scope, "devices.bulk_delete") do
      {:noreply, assign(socket, :show_bulk_delete_modal, true)}
    else
      {:noreply, put_flash(socket, :error, "You are not authorized to bulk delete devices")}
    end
  end

  def handle_event("open_bulk_availability_source_modal", _params, socket) do
    if RBAC.can?(socket.assigns.current_scope, "devices.bulk_edit") do
      {:noreply, assign(socket, :show_bulk_availability_source_modal, true)}
    else
      {:noreply, put_flash(socket, :error, "You are not authorized to bulk edit devices")}
    end
  end

  # Cancel/X is a no-op for the toolbar selection: the modal's target scope is
  # modal-local, so a pre-existing `selected_devices`/`select_all_matching`
  # survives opening and cancelling the modal.
  def handle_event("close_bulk_edit_modal", _params, socket) do
    {:noreply,
     socket
     |> assign(:show_bulk_edit_modal, false)
     |> assign(:bulk_edit_form, to_form(%{"tags" => ""}, as: :bulk))
     |> assign(:bulk_scope_form, Helpers.bulk_scope_form())
     |> assign(:bulk_state_form, Helpers.bulk_state_form())
     |> assign(:bulk_target_scope, "selected")
     |> assign(:bulk_target_matching_count, nil)
     |> assign(:bulk_stop_on_error, false)}
  end

  def handle_event("close_bulk_delete_modal", _params, socket) do
    {:noreply, reset_bulk_delete_modal(socket)}
  end

  def handle_event("close_bulk_availability_source_modal", _params, socket) do
    {:noreply,
     socket
     |> assign(:show_bulk_availability_source_modal, false)
     |> assign(:availability_source_form, Helpers.availability_source_form())}
  end

  def handle_event("toggle_select_all_matching", _params, socket) do
    current = socket.assigns.select_all_matching

    socket =
      if current do
        reset_selection(socket)
      else
        query = applied_query(socket)
        total = IndexData.get_total_matching_count(socket.assigns.current_scope, query)

        socket
        |> assign(:select_all_matching, true)
        |> assign(:total_matching_count, total)
        |> assign(:matching_count_query, query)
      end

    {:noreply, socket}
  end

  # The modal's target scope is modal-local, deliberately separate from the
  # toolbar's shared `select_all_matching`. Cancel must not disturb the toolbar
  # selection, and the modal must not arm the whole-result-set scope for the
  # toolbar's Delete/Availability buttons.
  defp assign_bulk_state_defaults(socket) do
    socket
    |> assign(:bulk_target_scope, "selected")
    |> assign(:bulk_target_matching_count, matching_count_for_modal(socket))
    |> assign(:bulk_target_matching_query, applied_query(socket))
    |> assign(:bulk_scope_form, Helpers.bulk_scope_form())
    |> assign(:bulk_state_form, Helpers.bulk_state_form())
  end

  # The modal's "All N matching" option needs N up front. Only run the count
  # when a filter is present, mirroring the toolbar, which offers the
  # all-matching scope under the same condition.
  defp matching_count_for_modal(socket) do
    if has_any_filter?(socket.assigns.srql) do
      IndexData.get_total_matching_count(socket.assigns.current_scope, applied_query(socket))
    end
  end

  def selected_uids(socket) do
    if socket.assigns.select_all_matching do
      all_matching_uids(socket)
    else
      {:ok, explicit_selected_uids(socket)}
    end
  end

  def selected_uids_for_scope(socket, "all_matching"), do: all_matching_uids(socket)
  def selected_uids_for_scope(socket, _scope), do: {:ok, explicit_selected_uids(socket)}

  def validate_device_selection(socket) do
    cond do
      not socket.assigns.select_all_matching and
          MapSet.size(socket.assigns.selected_devices) == 0 ->
        {:error, "Select at least one device first."}

      socket.assigns.select_all_matching and
          not is_integer(socket.assigns.total_matching_count) ->
        {:error, "Unable to determine selection size. Please try again."}

      socket.assigns.select_all_matching and
          socket.assigns[:matching_count_query] != applied_query(socket) ->
        {:error, @query_changed}

      true ->
        :ok
    end
  end

  def validate_device_selection_for_scope(socket, "all_matching") do
    cond do
      not is_integer(socket.assigns.bulk_target_matching_count) ->
        {:error, "Unable to determine selection size. Please try again."}

      socket.assigns[:bulk_target_matching_query] != applied_query(socket) ->
        {:error, @query_changed}

      true ->
        :ok
    end
  end

  def validate_device_selection_for_scope(socket, _scope) do
    if MapSet.size(socket.assigns.selected_devices) == 0 do
      {:error, "Select at least one device first."}
    else
      :ok
    end
  end

  @doc """
  Drops an all-matching selection once the applied query is no longer the one
  it was counted for. A refresh of the same query keeps it.
  """
  def forget_stale_all_matching(socket) do
    if socket.assigns.select_all_matching and
         socket.assigns[:matching_count_query] != applied_query(socket) do
      reset_selection(socket)
    else
      socket
    end
  end

  def reset_selection(socket) do
    socket
    |> assign(:select_all_matching, false)
    |> assign(:selected_devices, MapSet.new())
    |> assign(:total_matching_count, nil)
    |> assign(:matching_count_query, nil)
  end

  def reset_bulk_delete_modal(socket) do
    socket
    |> assign(:show_bulk_delete_modal, false)
    |> assign(:bulk_delete_stop_on_error, false)
    |> assign(:bulk_delete_error_form, Helpers.bulk_error_form())
  end

  @doc false
  def visible_ansible_ineligible_count(devices, selected_devices) do
    devices
    |> visible_devices_by_uid()
    |> Enum.count(fn {uid, row} ->
      MapSet.member?(selected_devices, uid) and not AnsiblePanelRuntime.awx_managed?(row)
    end)
  end

  defp verify_awx_managed_selection(socket, uids) do
    visible_by_uid = visible_devices_by_uid(Map.get(socket.assigns, :devices, []))

    {visible_rows, missing_uids} =
      Enum.reduce(uids, {[], []}, fn uid, {rows, missing} ->
        case Map.fetch(visible_by_uid, uid) do
          {:ok, row} -> {[row | rows], missing}
          :error -> {rows, [uid | missing]}
        end
      end)

    cond do
      not Enum.all?(visible_rows, &AnsiblePanelRuntime.awx_managed?/1) ->
        {:error, @awx_only_error}

      missing_uids == [] ->
        :ok

      true ->
        verify_off_page_awx_devices(socket.assigns.current_scope, missing_uids)
    end
  end

  defp verify_off_page_awx_devices(scope, uids) do
    query =
      Device
      |> Ash.Query.for_read(:read, %{include_deleted: false}, scope: scope)
      |> Ash.Query.filter(uid in ^uids)

    case Ash.read(query, scope: scope, page: [limit: max(length(uids), 1)]) do
      {:ok, page} ->
        devices = if is_map(page) and Map.has_key?(page, :results), do: page.results, else: page
        loaded_by_uid = Map.new(devices, &{&1.uid, &1})

        if Enum.all?(uids, &awx_managed_loaded?(loaded_by_uid, &1)) do
          :ok
        else
          {:error, @awx_only_error}
        end

      {:error, _reason} ->
        {:error, @awx_verification_failed}
    end
  end

  defp awx_managed_loaded?(loaded_by_uid, uid) do
    case Map.fetch(loaded_by_uid, uid) do
      {:ok, device} -> AnsiblePanelRuntime.awx_managed?(device)
      :error -> false
    end
  end

  defp visible_devices_by_uid(devices) when is_list(devices) do
    Enum.reduce(devices, %{}, fn
      row, acc when is_map(row) ->
        case Map.get(row, "uid") || Map.get(row, "id") do
          uid when is_binary(uid) -> Map.put(acc, uid, row)
          _ -> acc
        end

      _row, acc ->
        acc
    end)
  end

  defp visible_devices_by_uid(_devices), do: %{}

  defp all_matching_uids(socket) do
    IndexData.get_all_matching_uids(socket.assigns.current_scope, applied_query(socket))
  end

  defp applied_query(socket), do: Map.get(socket.assigns.srql || %{}, :query, "")

  defp explicit_selected_uids(socket) do
    socket.assigns.selected_devices
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
  end
end
