defmodule ServiceRadarWebNGWeb.DeviceLive.Index do
  @moduledoc false
  use ServiceRadarWebNGWeb, :live_view

  import ServiceRadarWebNGWeb.DeviceLive.IndexRefresh,
    only: [
      apply_device_enrichments: 3,
      apply_device_icmp: 3,
      apply_device_stats: 3,
      cancel_device_refresh_timer: 1,
      clear_task_ref: 3,
      log_device_task_exit: 2,
      refresh_devices: 2,
      remember_list_params: 3,
      schedule_device_refresh: 1,
      task_ref: 1
    ]

  alias ServiceRadar.Inventory.DevicePubSub
  alias ServiceRadarWebNG.Dashboards.SystemReports
  alias ServiceRadarWebNGWeb.CompositeChecks.Catalog, as: CompositeCatalog
  alias ServiceRadarWebNGWeb.DeviceLive.IndexData
  alias ServiceRadarWebNGWeb.DeviceLive.IndexEvents
  alias ServiceRadarWebNGWeb.DeviceLive.IndexEvents.BulkGroups
  alias ServiceRadarWebNGWeb.DeviceLive.IndexEvents.DeviceManagement
  alias ServiceRadarWebNGWeb.DeviceLive.IndexEvents.Helpers
  alias ServiceRadarWebNGWeb.DeviceLive.IndexEvents.Selection
  alias ServiceRadarWebNGWeb.DeviceLive.IndexView
  alias ServiceRadarWebNGWeb.SRQL.Page, as: SRQLPage

  require Logger

  Module.register_attribute(__MODULE__, :sobelow_skip, accumulate: true)

  @default_limit 20

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      DevicePubSub.subscribe()
    end

    {:ok,
     socket
     |> assign(:page_title, page_title(socket.assigns.live_action))
     |> assign(:devices, [])
     |> assign(:icmp_sparklines, %{})
     |> assign(:icmp_error, nil)
     |> assign(:availability_by_device, %{})
     |> assign(:snmp_presence, %{})
     |> assign(:sysmon_presence, %{})
     |> assign(:sysmon_profiles_by_device, %{})
     |> assign(:agent_device_uids, MapSet.new())
     |> assign(:device_enrichment_task, nil)
     |> assign(:device_stats_task, nil)
     |> assign(:device_refresh_timer, nil)
     |> assign(:device_refresh_pending, false)
     |> assign(:limit, @default_limit)
     |> assign(:total_device_count, nil)
     |> assign(:managed_device_count, nil)
     |> assign(:managed_device_limit, nil)
     |> assign(:managed_device_limit_exceeded, false)
     |> assign(:current_page, 1)
     # Device stats for cards
     |> assign(:device_stats, IndexData.default_device_stats())
     |> assign(:device_stats_loading, true)
     |> assign(:device_stats_loaded, false)
     # Bulk selection
     |> Selection.reset_selection()
     |> assign(:northbound_device_actions, [])
     |> assign(:northbound_device_actions_loading, connected?(socket))
     |> assign(:show_northbound_action_modal, false)
     |> assign(:northbound_action_form, to_form(%{}, as: :action))
     |> assign(:northbound_action_error, nil)
     |> assign(:northbound_launch_action, nil)
     |> assign(:show_bulk_edit_modal, false)
     |> assign(:show_bulk_delete_modal, false)
     |> assign(:show_bulk_availability_source_modal, false)
     |> assign(:show_bulk_groups_modal, false)
     |> assign(:bulk_groups_options, [])
     |> assign(:bulk_groups_form, BulkGroups.default_form())
     |> assign(:bulk_edit_form, to_form(%{"tags" => ""}, as: :bulk))
     |> assign(:bulk_state_form, Helpers.bulk_state_form())
     |> assign(:bulk_scope_form, Helpers.bulk_scope_form())
     |> assign(:bulk_target_scope, "selected")
     |> assign(:bulk_target_matching_count, nil)
     |> assign(:bulk_target_matching_query, nil)
     |> assign(:bulk_stop_on_error, false)
     |> assign(:bulk_delete_stop_on_error, false)
     |> assign(:bulk_delete_error_form, Helpers.bulk_error_form())
     |> assign(:availability_source_form, Helpers.availability_source_form())
     |> assign(
       :availability_source_agent_options,
       IndexData.load_availability_source_agent_options(socket.assigns.current_scope)
     )
     |> assign(:breakdown_modal, nil)
     # Enabled composite checks and their authored verdicts, for the verdict
     # filter. Loaded once on mount: checks change on operator action, not on
     # every device refresh.
     |> assign(
       :composite_checks,
       CompositeCatalog.enabled_with_verdicts(scope: socket.assigns.current_scope)
     )
     |> assign(:composite_verdicts_by_device, %{})
     # Device management modals
     |> assign(:show_add_device_modal, false)
     |> assign(:show_import_modal, false)
     |> assign(:add_device_form, to_form(%{}, as: :device))
     # CSV import
     |> assign(:csv_preview, nil)
     |> assign(:csv_errors, [])
     |> assign(:csv_warnings, [])
     |> assign(:importing, false)
     |> assign(:import_preset, :devices)
     |> assign(:import_dry_run, false)
     |> assign(:import_progress, nil)
     |> assign(:import_job_id, nil)
     |> assign(:import_credential_preview, nil)
     |> assign(:import_result, nil)
     |> assign(:import_skipped, [])
     |> assign(:import_skipped_count, 0)
     |> assign(:csv_skipped_count, 0)
     |> assign(:import_partition, "default")
     |> assign(:import_partition_error, nil)
     |> assign(:import_partition_options, [{"Default", "default"}])
     |> allow_upload(:csv_file,
       accept: ~w(.csv),
       max_entries: 1,
       max_file_size: 10_000_000
     )
     |> SRQLPage.init("devices", default_limit: @default_limit)
     |> IndexEvents.maybe_load_northbound_device_actions()}
  end

  @impl true
  def handle_params(params, uri, socket) do
    params = maybe_put_new_devices_query(socket.assigns.live_action, params)

    {:noreply,
     socket
     |> cancel_device_refresh_timer()
     |> remember_list_params(params, uri)
     |> refresh_devices(list_params: params)
     |> Selection.forget_stale_all_matching()
     |> maybe_open_import_from_params(params)}
  end

  @impl true
  def handle_info({:device_created, _uid, _device}, socket) do
    {:noreply, schedule_device_refresh(socket)}
  end

  def handle_info({:device_updated, uid, _device}, socket) do
    if displayed_device_uid?(socket, uid) do
      {:noreply, schedule_device_refresh(socket)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:availability_history_stored, _uids}, socket), do: {:noreply, socket}

  def handle_info({:device_deleted, _uid}, socket) do
    {:noreply, schedule_device_refresh(socket)}
  end

  def handle_info({:bulk_device_import_progress, import_id, progress}, socket) do
    {:noreply, DeviceManagement.apply_import_progress(socket, import_id, progress)}
  end

  def handle_info({:bulk_device_import_completed, import_id, summary}, socket) do
    {:noreply, DeviceManagement.apply_background_import_completed(socket, import_id, summary)}
  end

  def handle_info({:bulk_device_import_failed, import_id, %{error: error}}, socket) do
    {:noreply, DeviceManagement.apply_background_import_failed(socket, import_id, error)}
  end

  def handle_info(:refresh_devices_from_pubsub, socket) do
    {:noreply,
     socket
     |> assign(:device_refresh_timer, nil)
     |> refresh_devices(preserve_async_data?: true)}
  end

  def handle_info({:device_icmp_loaded, token, icmp}, socket) do
    apply_device_icmp(socket, token, icmp)
  end

  def handle_info({:device_enrichments_loaded, token, enrichments}, socket) do
    # Backward compatibility path for previous message format.
    apply_device_enrichments(socket, token, enrichments)
  end

  def handle_info({:device_stats_loaded, token, stats}, socket) do
    # Backward compatibility path for previous message format.
    apply_device_stats(socket, token, stats)
  end

  def handle_info({ref, {:device_enrichments_loaded, token, enrichments}}, socket) do
    socket = clear_task_ref(socket, :device_enrichment_task, ref)
    Process.demonitor(ref, [:flush])
    apply_device_enrichments(socket, token, enrichments)
  end

  def handle_info({ref, {:device_stats_loaded, token, stats}}, socket) do
    socket = clear_task_ref(socket, :device_stats_task, ref)
    Process.demonitor(ref, [:flush])
    apply_device_stats(socket, token, stats)
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, socket) do
    cond do
      task_ref(socket.assigns[:device_stats_task]) == ref ->
        log_device_task_exit(:stats, reason)

        {:noreply,
         socket
         |> clear_task_ref(:device_stats_task, ref)
         |> assign(:device_stats_loading, false)}

      task_ref(socket.assigns[:device_enrichment_task]) == ref ->
        log_device_task_exit(:enrichment, reason)
        {:noreply, clear_task_ref(socket, :device_enrichment_task, ref)}

      true ->
        {:noreply, socket}
    end
  end

  @impl true
  def handle_async({:device_enrichment, token}, {:ok, enrichments}, socket) do
    socket = clear_task_ref(socket, :device_enrichment_task, {:device_enrichment, token})
    apply_device_enrichments(socket, token, enrichments)
  end

  def handle_async({:device_enrichment, token}, {:exit, reason}, socket) do
    log_device_task_exit(:enrichment, reason)

    socket = clear_task_ref(socket, :device_enrichment_task, {:device_enrichment, token})

    {:noreply, socket}
  end

  def handle_async({:device_stats, token}, {:ok, stats}, socket) do
    socket = clear_task_ref(socket, :device_stats_task, {:device_stats, token})
    apply_device_stats(socket, token, stats)
  end

  def handle_async({:device_stats, token}, {:exit, reason}, socket) do
    if socket.assigns.device_stats_task == {:device_stats, token} do
      log_device_task_exit(:stats, reason)

      socket =
        socket
        |> clear_task_ref(:device_stats_task, {:device_stats, token})
        |> assign(:device_stats_loading, false)

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  def handle_async(:import_devices, {:ok, result}, socket) do
    {:noreply, DeviceManagement.apply_import_result(socket, result)}
  end

  # No such path existed before this change: the import ran synchronously inside
  # handle_event, so a crash took the whole LiveView with it rather than being
  # reportable to the operator.
  def handle_async(:import_devices, {:exit, reason}, socket) do
    Logger.warning("Device CSV import failed: #{inspect(reason)}")
    {:noreply, DeviceManagement.apply_import_failure(socket, reason)}
  end

  def handle_async(:northbound_device_actions, {:ok, actions}, socket) when is_list(actions) do
    {:noreply,
     socket
     |> assign(:northbound_device_actions, actions)
     |> assign(:northbound_device_actions_loading, false)}
  end

  def handle_async(:northbound_device_actions, {:exit, reason}, socket) do
    Logger.warning("Failed to load northbound device actions: #{inspect(reason)}")

    {:noreply,
     socket
     |> assign(:northbound_device_actions, [])
     |> assign(:northbound_device_actions_loading, false)}
  end

  @impl true
  def handle_event(event, params, socket), do: IndexEvents.handle_event(event, params, socket)

  @impl true
  def render(assigns), do: IndexView.render(assigns)

  defp page_title(:new_devices), do: "New devices"
  defp page_title(_live_action), do: "Devices"

  defp maybe_put_new_devices_query(:new_devices, params) do
    query = Map.get(params, "q")

    if is_binary(query) and String.trim(query) != "" do
      params
    else
      case SystemReports.new_devices_query() do
        nil -> params
        q -> Map.put(params, "q", q)
      end
    end
  end

  defp maybe_put_new_devices_query(_live_action, params), do: params

  defp maybe_open_import_from_params(socket, %{"import" => "cameras"}) do
    if connected?(socket) and not socket.assigns.show_import_modal do
      DeviceManagement.open_import_modal_from_params(socket, :cameras)
    else
      socket
    end
  end

  defp maybe_open_import_from_params(socket, _params), do: socket

  defp displayed_device_uid?(socket, uid) when is_binary(uid) do
    socket.assigns
    |> Map.get(:devices, [])
    |> Enum.any?(fn device ->
      is_map(device) and (Map.get(device, "uid") == uid or Map.get(device, "id") == uid)
    end)
  end

  defp displayed_device_uid?(_socket, _uid), do: false
end
