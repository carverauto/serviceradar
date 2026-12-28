defmodule ServiceRadarWebNGWeb.DeviceLive.IndexRefresh do
  @moduledoc false
  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadarWebNG.RuntimeLimits
  alias ServiceRadarWebNG.TenantUsage
  alias ServiceRadarWebNGWeb.DeviceLive.IndexData
  alias ServiceRadarWebNGWeb.SRQL.Page, as: SRQLPage

  require Logger

  @default_limit 20
  @max_limit 100
  @device_pubsub_refresh_debounce_ms 5_000

  # Keep page/cursor so a later PubSub refresh reloads the same list window
  # instead of jumping back to the head.
  def remember_list_params(socket, params, uri) when is_map(params) do
    socket
    |> assign(:last_params, params)
    |> assign(:last_uri, uri)
  end

  def refresh_devices(socket, opts \\ []) do
    if Keyword.get(opts, :preserve_async_data?, false) and device_tasks_pending?(socket) do
      assign(socket, :device_refresh_pending, true)
    else
      socket
      |> cancel_device_refresh_timer()
      |> cancel_device_tasks()
      |> assign(:device_refresh_pending, false)
      |> load_devices(opts)
    end
  end

  defp load_devices(socket, opts) do
    params =
      opts
      |> Keyword.get(:list_params, Map.get(socket.assigns, :last_params, %{}))
      |> IndexData.include_inactive_inventory_params()

    uri = Map.get(socket.assigns, :last_uri, "/devices")
    preserve_async_data? = Keyword.get(opts, :preserve_async_data?, false)
    stats_loaded? = Map.get(socket.assigns, :device_stats_loaded, false)

    {default_limit, max_limit} = list_limits(socket)

    socket =
      SRQLPage.load_list(socket, params, uri, :devices,
        default_limit: default_limit,
        max_limit: max_limit
      )

    scope = Map.get(socket.assigns, :current_scope)
    query = Map.get(socket.assigns.srql || %{}, :query, "")
    current_page = Map.get(socket.assigns, :pagination_page) || IndexData.parse_page_param(params)
    token = System.unique_integer([:positive])

    socket =
      socket
      |> assign(
        device_enrichment_token: token,
        current_page: current_page,
        device_enrichment_task: nil,
        device_stats_task: nil,
        device_stats_loading: not (preserve_async_data? and stats_loaded?)
      )
      |> maybe_clear_async_device_data(preserve_async_data?)

    if connected?(socket) do
      socket
      |> start_device_enrichment_task(token, scope, query, socket.assigns.devices)
      |> start_device_stats_task(token, scope)
    else
      socket
    end
  end

  def schedule_device_refresh(socket) do
    cond do
      device_tasks_pending?(socket) ->
        assign(socket, :device_refresh_pending, true)

      socket.assigns[:device_refresh_timer] ->
        socket

      true ->
        timer =
          Process.send_after(
            self(),
            :refresh_devices_from_pubsub,
            @device_pubsub_refresh_debounce_ms
          )

        assign(socket, :device_refresh_timer, timer)
    end
  end

  defp device_tasks_pending?(socket) do
    not is_nil(socket.assigns[:device_enrichment_task]) or
      not is_nil(socket.assigns[:device_stats_task])
  end

  defp cancel_device_tasks(socket) do
    Enum.reduce([:device_enrichment_task, :device_stats_task], socket, fn key, acc ->
      case acc.assigns[key] do
        nil ->
          acc

        %Task{} = task ->
          Task.shutdown(task, :brutal_kill)
          assign(acc, key, nil)

        task ->
          acc |> cancel_async(task) |> assign(key, nil)
      end
    end)
  end

  def cancel_device_refresh_timer(socket) do
    if timer = socket.assigns[:device_refresh_timer] do
      Process.cancel_timer(timer)
    end

    assign(socket, :device_refresh_timer, nil)
  end

  defp maybe_clear_async_device_data(socket, true), do: socket

  defp maybe_clear_async_device_data(socket, false) do
    assign(socket,
      icmp_sparklines: %{},
      icmp_error: nil,
      availability_by_device: %{},
      snmp_presence: %{},
      sysmon_presence: %{},
      sysmon_profiles_by_device: %{},
      total_device_count: nil
    )
  end

  def log_device_task_exit(kind, {:shutdown, :cancel}) do
    Logger.debug("Device #{kind} task canceled")
  end

  def log_device_task_exit(kind, :shutdown) do
    Logger.debug("Device #{kind} task shut down")
  end

  def log_device_task_exit(kind, reason) do
    Logger.warning("Device #{kind} task failed: #{inspect(reason)}")
  end

  defp load_managed_device_limit_advisory do
    case RuntimeLimits.managed_device_limit() do
      limit when is_integer(limit) ->
        managed_device_count = TenantUsage.managed_device_count()

        %{
          managed_device_limit: limit,
          managed_device_count: managed_device_count,
          managed_device_limit_exceeded: managed_device_count > limit
        }

      _ ->
        %{
          managed_device_limit: nil,
          managed_device_count: nil,
          managed_device_limit_exceeded: false
        }
    end
  end

  defp start_device_enrichment_task(socket, token, scope, query, devices) do
    task = {:device_enrichment, token}
    owner = self()

    socket
    |> assign(:device_enrichment_task, task)
    |> start_async(task, fn ->
      icmp = IndexData.build_icmp_enrichments(scope, devices)
      send(owner, {:device_icmp_loaded, token, icmp})
      IndexData.build_device_enrichments(scope, query, devices)
    end)
  end

  defp start_device_stats_task(socket, token, scope) do
    task = {:device_stats, token}

    socket
    |> assign(:device_stats_task, task)
    |> start_async(task, fn ->
      srql = srql_module()
      stats = IndexData.load_device_stats(srql, scope)
      advisory = load_managed_device_limit_advisory()
      {stats, advisory}
    end)
  end

  def clear_task_ref(socket, key, ref) do
    socket =
      case Map.get(socket.assigns, key) do
        %Task{ref: ^ref} -> assign(socket, key, nil)
        ^ref -> assign(socket, key, nil)
        _ -> socket
      end

    if socket.assigns[:device_refresh_pending] == true and not device_tasks_pending?(socket) do
      socket
      |> assign(:device_refresh_pending, false)
      |> schedule_device_refresh()
    else
      socket
    end
  end

  def task_ref(%Task{ref: ref}), do: ref
  def task_ref(_), do: nil

  defp srql_module do
    Application.get_env(:serviceradar_web_ng, :srql_module, ServiceRadarWebNG.SRQL)
  end

  def apply_device_enrichments(socket, token, enrichments) do
    if socket.assigns[:device_enrichment_token] == token do
      {:noreply,
       assign(socket,
         availability_by_device: enrichments.availability_by_device,
         snmp_presence: enrichments.snmp_presence,
         sysmon_presence: enrichments.sysmon_presence,
         sysmon_profiles_by_device: enrichments.sysmon_profiles_by_device,
         agent_device_uids: enrichments.agent_device_uids,
         composite_verdicts_by_device: enrichments.composite_verdicts_by_device,
         total_device_count: enrichments.total_device_count
       )}
    else
      {:noreply, socket}
    end
  end

  def apply_device_icmp(socket, token, icmp) do
    if socket.assigns[:device_enrichment_token] == token do
      {:noreply, assign(socket, icmp_sparklines: icmp.icmp_sparklines, icmp_error: icmp.icmp_error)}
    else
      {:noreply, socket}
    end
  end

  def apply_device_stats(socket, token, {stats, advisory}) do
    if socket.assigns[:device_enrichment_token] == token do
      {:noreply,
       assign(socket,
         device_stats: stats,
         device_stats_loading: false,
         device_stats_loaded: true,
         managed_device_limit: advisory.managed_device_limit,
         managed_device_count: advisory.managed_device_count,
         managed_device_limit_exceeded: advisory.managed_device_limit_exceeded
       )}
    else
      {:noreply, socket}
    end
  end

  def apply_device_stats(socket, token, stats) do
    if socket.assigns[:device_enrichment_token] == token do
      {:noreply,
       assign(socket,
         device_stats: stats,
         device_stats_loading: false,
         device_stats_loaded: true
       )}
    else
      {:noreply, socket}
    end
  end

  defp list_limits(%{assigns: %{live_action: :new_devices}}) do
    {200, 200}
  end

  defp list_limits(_socket), do: {@default_limit, @max_limit}
end
