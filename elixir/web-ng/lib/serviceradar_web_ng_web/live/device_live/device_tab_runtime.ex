defmodule ServiceRadarWebNGWeb.DeviceLive.DeviceTabRuntime do
  @moduledoc false

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [cancel_async: 2, connected?: 1, start_async: 3, stream: 4]

  import ServiceRadarWebNGWeb.DeviceLive.VisibilityComponents,
    only: [active_fingerprint_tab_visible?: 2]

  alias ServiceRadar.NetworkDiscovery.L2Inventory.Queries, as: L2Queries
  alias ServiceRadar.Routing.Queries, as: RoutingQueries
  alias ServiceRadarWebNG.Devices.MergedAvailability
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.DeviceLive.AvailabilityData
  alias ServiceRadarWebNGWeb.DeviceLive.FlowData
  alias ServiceRadarWebNGWeb.DeviceLive.InterfaceData
  alias ServiceRadarWebNGWeb.DeviceLive.MtrRuntime
  alias ServiceRadarWebNGWeb.DeviceLive.NorthboundInterfaceRuntime
  alias ServiceRadarWebNGWeb.DeviceLive.QueryData
  alias ServiceRadarWebNGWeb.DeviceLive.SnmpTrapData
  alias ServiceRadarWebNGWeb.DeviceLive.SysmonProfileData

  require Logger

  @gnmi_live_refresh_ms 10_000
  @device_table_page_size 50
  @l2_subtabs ~w(vlans stp arp fdb neighbours)
  @routing_sections ~w(bgp igp bfd l2vpn)

  @valid_tabs ~w(
    details
    software
    snmp
    interfaces
    flows
    logs
    snmp_traps
    profiles
    active-fingerprint
    process-listeners
    sysmon
    mtr
    health
    hardware_inventory
    l2
    routing
    guests
    events
    alerts
  )

  def normalize_requested_tab(url_tab, fallback_tab) do
    if url_tab in @valid_tabs, do: url_tab, else: fallback_tab
  end

  def same_device_and_limit?(socket, uid, limit) do
    uid == socket.assigns.device_uid and limit == socket.assigns.limit
  end

  def resolve_active_tab(socket, requested_tab) do
    requested_tab
    |> resolve_active_tab(
      socket.assigns.has_ifaces,
      socket.assigns.has_flows,
      socket.assigns.has_logs,
      socket.assigns.has_mtr,
      socket.assigns.has_virtualization_guests,
      Map.get(socket.assigns, :has_snmp_traps, false),
      socket.assigns
    )
    |> authorize_active_tab(Map.get(socket.assigns, :device_row), socket.assigns.current_scope)
  end

  def resolve_active_tab(
        requested_tab,
        has_ifaces,
        has_flows,
        has_logs,
        has_mtr,
        has_virtualization_guests,
        has_snmp_traps \\ false,
        hardware_tabs \\ %{}
      ) do
    has_hardware_health = Map.get(hardware_tabs, :has_hardware_health, false)
    has_hardware_inventory = Map.get(hardware_tabs, :has_hardware_inventory, false)

    case requested_tab do
      "interfaces" when not has_ifaces -> "details"
      "flows" when not has_flows -> "details"
      "logs" when not has_logs -> "details"
      "snmp_traps" when not has_snmp_traps -> "details"
      "mtr" when not has_mtr -> "details"
      "guests" when not has_virtualization_guests -> "details"
      "health" when not has_hardware_health -> "details"
      "hardware_inventory" when not has_hardware_inventory -> "details"
      tab -> tab
    end
  end

  def authorize_active_tab("active-fingerprint", row, scope) do
    if active_fingerprint_tab_visible?(row, scope), do: "active-fingerprint", else: "details"
  end

  def authorize_active_tab("l2", _row, scope) do
    if RBAC.can?(scope, "devices.view"), do: "l2", else: "details"
  end

  def authorize_active_tab("routing", _row, scope) do
    if RBAC.can?(scope, "observability.events.view"), do: "routing", else: "details"
  end

  def authorize_active_tab(tab, _row, _scope), do: tab

  # A same-device details refresh sets details_loading while the supplemental
  # batch is in flight. Tabs that already have rows must stay rendered —
  # treating details_loading as a full-tab spinner replaces the table with
  # "Loading network interfaces" on every SNMP last_seen broadcast.
  def tab_content_loading?(tab_loading?, details_loading?, rows) when is_list(rows) do
    tab_loading? or (details_loading? and rows == [])
  end

  def tab_content_loading?(tab_loading?, details_loading?, _rows) do
    tab_loading? or details_loading?
  end

  def reload_interfaces?(assigns) do
    not assigns.interfaces_loading and assigns.network_interfaces == []
  end

  def handle_same_device_params(socket, uid, limit, requested_tab, cursor, srql_module, opts) do
    active_tab = resolve_active_tab(socket, requested_tab)
    srql = QueryData.srql_for_tab_if_needed(active_tab, uid, limit, socket.assigns.srql)

    socket =
      socket
      |> reload_for_active_tab(active_tab, uid, cursor, srql_module, opts)
      |> maybe_load_mtr_for_active_tab(active_tab)

    {:noreply,
     socket
     |> assign(:active_tab, active_tab)
     |> assign(:srql, srql)
     |> NorthboundInterfaceRuntime.maybe_load_actions()}
  end

  def reload_for_active_tab(socket, active_tab, uid, cursor, srql_module, opts) do
    socket
    |> maybe_reload_availability_for_active_tab(active_tab, uid, srql_module)
    |> maybe_reload_flows_for_active_tab(active_tab, uid, cursor, srql_module, opts)
    |> maybe_reload_logs_for_active_tab(active_tab, uid, cursor, srql_module, opts)
    |> maybe_reload_snmp_traps_for_active_tab(active_tab, uid, cursor, srql_module, opts)
    |> maybe_reload_interfaces_for_active_tab(active_tab, uid, srql_module)
    |> load_routing_and_l2_for_tab(active_tab, uid)
    |> maybe_reload_profiles_for_active_tab(active_tab, uid)
  end

  def load_routing_and_l2_for_tab(socket, active_tab, uid) do
    socket
    |> maybe_load_lag_members_for_active_tab(active_tab, uid)
    |> maybe_load_l2_for_active_tab(active_tab, uid)
    |> maybe_load_routing_for_active_tab(active_tab, uid)
  end

  def device_table_page_size, do: @device_table_page_size

  def load_l2_data(socket, uid, opts \\ [])

  def load_l2_data(socket, uid, opts) when is_binary(uid) and uid != "" do
    if RBAC.can?(socket.assigns[:current_scope], "devices.view") do
      tab = Keyword.get(opts, :subtab, Map.get(socket.assigns, :l2_subtab, "vlans"))
      page_override = Keyword.get(opts, :page)
      page_size = Keyword.get(opts, :page_size, @device_table_page_size)
      queries = Keyword.get(opts, :l2_queries, L2Queries)

      if tab in @l2_subtabs do
        pages = Map.get(socket.assigns, :l2_pages, %{})
        page = parse_page(page_override || Map.get(pages, tab, 1))
        offset = (page - 1) * page_size
        result = fetch_l2_rows(queries, tab, uid, page_size + 1, offset)

        apply_table_result(socket, tab, result, %{
          page: page,
          page_size: page_size,
          stream_key: l2_stream_key(tab),
          pages_key: :l2_pages,
          has_next_key: :l2_has_next,
          counts_key: :l2_row_counts,
          errors_key: :l2_errors,
          error_msg: l2_error_message(tab)
        })
      else
        socket
      end
    else
      socket
    end
  end

  def load_l2_data(socket, _uid, _opts), do: socket

  def load_routing_data(socket, uid, opts \\ [])

  def load_routing_data(socket, uid, opts) when is_binary(uid) and uid != "" do
    if RBAC.can?(socket.assigns[:current_scope], "observability.events.view") do
      section = Keyword.get(opts, :section, :all)
      sections = if section == :all, do: @routing_sections, else: [section]
      page_override = Keyword.get(opts, :page)
      page_size = Keyword.get(opts, :page_size, @device_table_page_size)
      queries = Keyword.get(opts, :routing_queries, RoutingQueries)

      Enum.reduce(sections, socket, fn sec, acc ->
        if sec in @routing_sections do
          pages = Map.get(acc.assigns, :routing_pages, %{})
          page = parse_page(page_override || Map.get(pages, sec, 1))
          offset = (page - 1) * page_size
          result = fetch_routing_rows(queries, sec, uid, page_size + 1, offset)

          apply_table_result(acc, sec, result, %{
            page: page,
            page_size: page_size,
            stream_key: routing_stream_key(sec),
            pages_key: :routing_pages,
            has_next_key: :routing_has_next,
            counts_key: :routing_row_counts,
            errors_key: :routing_errors,
            error_msg: routing_error_message(sec)
          })
        else
          acc
        end
      end)
    else
      socket
    end
  end

  def load_routing_data(socket, _uid, _opts), do: socket

  defp apply_table_result(socket, key, result, %{
         page: page,
         page_size: page_size,
         stream_key: stream_key,
         pages_key: pages_key,
         has_next_key: has_next_key,
         counts_key: counts_key,
         errors_key: errors_key,
         error_msg: error_msg
       }) do
    pages = Map.get(socket.assigns, pages_key, %{})
    has_next_map = Map.get(socket.assigns, has_next_key, %{})
    counts_map = Map.get(socket.assigns, counts_key, %{})
    errors_map = Map.get(socket.assigns, errors_key, %{})

    case result do
      {:ok, rows} ->
        {page_rows, has_next?} = split_page(rows, page_size)

        socket
        |> assign(pages_key, Map.put(pages, key, page))
        |> assign(has_next_key, Map.put(has_next_map, key, has_next?))
        |> assign(counts_key, Map.put(counts_map, key, length(page_rows)))
        |> assign(errors_key, Map.delete(errors_map, key))
        |> stream(stream_key, page_rows, reset: true)

      {:error, _reason} ->
        socket
        |> assign(pages_key, Map.put(pages, key, page))
        |> assign(has_next_key, Map.put(has_next_map, key, false))
        |> assign(counts_key, Map.put(counts_map, key, 0))
        |> assign(errors_key, Map.put(errors_map, key, error_msg))
        |> stream(stream_key, [], reset: true)
    end
  end

  defp l2_error_message("vlans"), do: "Unable to load VLANs right now."
  defp l2_error_message("stp"), do: "Unable to load STP ports right now."
  defp l2_error_message("arp"), do: "Unable to load ARP/NDP entries right now."
  defp l2_error_message("fdb"), do: "Unable to load FDB entries right now."
  defp l2_error_message("neighbours"), do: "Unable to load L2 neighbours right now."

  defp routing_error_message("bgp"), do: "Unable to load BGP peers right now."
  defp routing_error_message("igp"), do: "Unable to load IGP adjacencies right now."
  defp routing_error_message("bfd"), do: "Unable to load BFD sessions right now."
  defp routing_error_message("l2vpn"), do: "Unable to load L2VPN services right now."

  defp maybe_load_lag_members_for_active_tab(socket, "interfaces", uid) when is_binary(uid) and uid != "" do
    members = safe_call(fn -> L2Queries.lag_members_by_interface(uid) end, %{})
    assign(socket, :lag_members_by_interface, members)
  end

  defp maybe_load_lag_members_for_active_tab(socket, _tab, _uid), do: socket

  defp maybe_load_l2_for_active_tab(socket, "l2", uid), do: load_l2_data(socket, uid)
  defp maybe_load_l2_for_active_tab(socket, _tab, _uid), do: socket

  defp maybe_load_routing_for_active_tab(socket, "routing", uid), do: load_routing_data(socket, uid)
  defp maybe_load_routing_for_active_tab(socket, _tab, _uid), do: socket

  defp fetch_l2_rows(queries, "vlans", uid, limit, offset) do
    safe_fetch_rows(fn -> queries.list_vlans(%{device_uid: uid, limit: limit, offset: offset}) end)
  end

  defp fetch_l2_rows(queries, "stp", uid, limit, offset) do
    safe_fetch_rows(fn -> queries.list_stp_ports(%{device_uid: uid, limit: limit, offset: offset}) end)
  end

  defp fetch_l2_rows(queries, "arp", uid, limit, offset) do
    safe_fetch_rows(fn -> queries.list_arp_entries(%{device_uid: uid, limit: limit, offset: offset}) end)
  end

  defp fetch_l2_rows(queries, "fdb", uid, limit, offset) do
    safe_fetch_rows(fn -> queries.list_fdb_entries(%{device_uid: uid, limit: limit, offset: offset}) end)
  end

  defp fetch_l2_rows(queries, "neighbours", uid, limit, offset) do
    safe_fetch_rows(fn -> queries.list_device_neighbours(uid, limit: limit, offset: offset) end)
  end

  defp fetch_routing_rows(queries, "bgp", uid, limit, offset) do
    safe_fetch_rows(fn -> queries.list_bgp_peers(%{device_uid: uid, limit: limit, offset: offset}) end)
  end

  defp fetch_routing_rows(queries, "igp", uid, limit, offset) do
    safe_fetch_rows(fn -> queries.list_igp_adjacencies(%{device_uid: uid, limit: limit, offset: offset}) end)
  end

  defp fetch_routing_rows(queries, "bfd", uid, limit, offset) do
    safe_fetch_rows(fn -> queries.list_bfd_sessions(%{device_uid: uid, limit: limit, offset: offset}) end)
  end

  defp fetch_routing_rows(queries, "l2vpn", uid, limit, offset) do
    safe_fetch_rows(fn -> queries.list_l2vpn_services(%{device_uid: uid, limit: limit, offset: offset}) end)
  end

  defp safe_fetch_rows(fun) do
    case fun.() do
      {:ok, rows} when is_list(rows) -> {:ok, rows}
      rows when is_list(rows) -> {:ok, rows}
      {:error, reason} -> {:error, reason}
      _ -> {:error, :unavailable}
    end
  rescue
    _ -> {:error, :unavailable}
  end

  defp l2_stream_key("vlans"), do: :device_l2_vlans
  defp l2_stream_key("stp"), do: :device_l2_stp_ports
  defp l2_stream_key("arp"), do: :device_l2_arp_entries
  defp l2_stream_key("fdb"), do: :device_l2_fdb_entries
  defp l2_stream_key("neighbours"), do: :device_l2_neighbours

  defp routing_stream_key("bgp"), do: :device_routing_bgp
  defp routing_stream_key("igp"), do: :device_routing_igp
  defp routing_stream_key("bfd"), do: :device_routing_bfd
  defp routing_stream_key("l2vpn"), do: :device_routing_l2vpn

  defp split_page(rows, page_size) do
    if length(rows) > page_size do
      {Enum.take(rows, page_size), true}
    else
      {rows, false}
    end
  end

  defp parse_page(page) when is_integer(page) and page > 0, do: page

  defp parse_page(raw) when is_binary(raw) do
    case Integer.parse(String.trim(raw)) do
      {n, ""} when n > 0 -> n
      _ -> 1
    end
  end

  defp parse_page(_), do: 1

  defp safe_call(fun, fallback) do
    fun.()
  rescue
    _ -> fallback
  end

  def maybe_reload_availability_for_active_tab(socket, "details", uid, srql_module) do
    agent_id = AvailabilityData.source_agent_id(socket.assigns[:device_row])
    source = {uid, agent_id}

    if connected?(socket) do
      socket =
        if socket.assigns[:availability_request_source] == source do
          socket
        else
          invalidate_availability(socket)
        end

      begin_availability_refresh(socket, uid, agent_id, source, srql_module)
    else
      socket
    end
  end

  def maybe_reload_availability_for_active_tab(socket, _tab, _uid, _srql_module), do: socket

  def availability_source_updated(socket, agent_id) do
    device_row = put_availability_source(socket.assigns[:device_row] || %{}, agent_id)

    results =
      Enum.map(socket.assigns[:results] || [], fn
        row when is_map(row) ->
          if (Map.get(row, "uid") || Map.get(row, :uid)) == socket.assigns.device_uid do
            put_availability_source(row, agent_id)
          else
            row
          end

        row ->
          row
      end)

    socket
    |> invalidate_availability()
    |> assign(:device_row, device_row)
    |> assign(:results, results)
  end

  defp put_availability_source(row, agent_id) do
    row
    |> Map.drop([:availability_source_agent_id, :availability_source_profile_id])
    |> Map.put("availability_source_agent_id", agent_id)
    |> Map.put("availability_source_profile_id", nil)
  end

  def invalidate_availability(socket) do
    socket =
      case socket.assigns[:availability_request_ref] do
        ref when is_reference(ref) ->
          {uid, _agent_id} = socket.assigns[:availability_request_source] || {socket.assigns.device_uid, nil}
          cancel_async(socket, {:device_availability, uid, ref})

        _ ->
          socket
      end

    socket
    |> assign(:availability, nil)
    |> assign(:availability_request_ref, nil)
    |> assign(:availability_request_source, nil)
  end

  defp begin_availability_refresh(socket, uid, agent_id, source, srql_module) do
    if is_nil(socket.assigns[:availability_request_ref]) do
      scope = socket.assigns.current_scope
      request_ref = make_ref()

      merged_availability =
        Map.get(socket.assigns, :merged_availability_loader, fn -> Map.get(MergedAvailability.load([uid]), uid) end)

      converged? =
        Map.get(socket.assigns, :availability_converged?, &MergedAvailability.converged?/0)

      socket
      |> assign(:availability_request_ref, request_ref)
      |> assign(:availability_request_source, source)
      |> start_async({:device_availability, uid, request_ref}, fn ->
        AvailabilityData.load_availability(srql_module, uid, scope,
          agent_id: agent_id,
          merged_availability: merged_availability,
          converged?: converged?
        )
      end)
    else
      socket
    end
  end

  @doc """
  Reloads only the availability timeline. A load already in flight may have read the
  history before the newly stored rows, so one more load runs after it completes.
  """
  def reload_availability(socket, uid, srql_module) do
    if is_reference(socket.assigns[:availability_request_ref]) do
      assign(socket, :availability_reload_pending, true)
    else
      maybe_reload_availability_for_active_tab(socket, socket.assigns[:active_tab], uid, srql_module)
    end
  end

  def run_pending_availability_reload(socket, srql_module) do
    if socket.assigns[:availability_reload_pending] == true and is_nil(socket.assigns[:availability_request_ref]) do
      socket
      |> assign(:availability_reload_pending, false)
      |> reload_availability(socket.assigns.device_uid, srql_module)
    else
      socket
    end
  end

  def finish_availability_refresh(socket, uid, request_ref, result) do
    source = {uid, AvailabilityData.source_agent_id(socket.assigns[:device_row])}

    if uid == socket.assigns.device_uid and request_ref == socket.assigns[:availability_request_ref] and
         source == socket.assigns[:availability_request_source] do
      socket = assign(socket, :availability_request_ref, nil)

      case result do
        {:ok, availability} ->
          assign(socket, :availability, availability)

        {:exit, _reason} ->
          Logger.warning("Device availability task failed")
          socket
      end
    else
      socket
    end
  end

  def maybe_reload_logs_for_active_tab(socket, "logs", uid, cursor, srql_module, opts) do
    if socket.assigns.logs_loading and socket.assigns.logs_cursor == cursor do
      socket
    else
      begin_logs_load(socket, uid, cursor, srql_module, opts)
    end
  end

  def maybe_reload_logs_for_active_tab(socket, _active_tab, _uid, _cursor, _srql_module, _opts), do: socket

  def maybe_reload_snmp_traps_for_active_tab(socket, "snmp_traps", uid, cursor, srql_module, opts) do
    if socket.assigns.snmp_traps_loading and socket.assigns.snmp_traps_cursor == cursor do
      socket
    else
      begin_snmp_traps_load(socket, uid, cursor, srql_module, opts)
    end
  end

  def maybe_reload_snmp_traps_for_active_tab(socket, _active_tab, _uid, _cursor, _srql_module, _opts), do: socket

  def maybe_load_mtr_for_active_tab(socket, "mtr") do
    MtrRuntime.load_traces(socket, get_device_ip(socket.assigns.results))
  end

  def maybe_load_mtr_for_active_tab(socket, _active_tab), do: socket

  defp maybe_reload_flows_for_active_tab(socket, "flows", uid, cursor, srql_module, opts) do
    if socket.assigns.flows_loading do
      socket
    else
      begin_flows_load(socket, uid, cursor, srql_module, opts)
    end
  end

  defp maybe_reload_flows_for_active_tab(socket, _active_tab, _uid, _cursor, _srql_module, _opts), do: socket

  defp begin_logs_load(socket, uid, cursor, srql_module, opts) do
    scope = socket.assigns.current_scope
    request_ref = make_ref()

    socket
    |> maybe_reset_logs(Keyword.get(opts, :preserve_rendered, false))
    |> assign(:logs_loading, false)
    |> assign(:logs_request_ref, request_ref)
    |> assign(:logs_cursor, cursor)
    |> assign(:has_logs, true)
    |> maybe_start_logs_async(uid, request_ref, srql_module, scope, cursor, opts)
  end

  # On a same-device refresh (preserve_rendered: true) keep the currently
  # rendered log rows on screen — the async result replaces them wholesale
  # when it lands instead of blanking the tab while the load is in flight.
  defp maybe_reset_logs(socket, true = _preserve_rendered?), do: socket

  defp maybe_reset_logs(socket, false = _preserve_rendered?) do
    socket
    |> assign(:device_logs, [])
    |> assign(:logs_pagination, %{})
    |> assign(:logs_error, nil)
  end

  defp maybe_start_logs_async(socket, uid, request_ref, srql_module, scope, cursor, opts) do
    if connected?(socket) do
      logs_limit = Keyword.fetch!(opts, :logs_limit)

      identities = device_log_identities(socket)
      hostnames = device_log_hostnames(socket)

      start_async(socket, {:device_logs, uid, request_ref}, fn ->
        QueryData.load_logs(srql_module, uid, scope, cursor, logs_limit, identities, hostnames)
      end)
    else
      socket
    end
  end

  defp begin_snmp_traps_load(socket, uid, cursor, srql_module, opts) do
    scope = socket.assigns.current_scope
    request_ref = make_ref()

    socket
    |> maybe_reset_snmp_traps(Keyword.get(opts, :preserve_rendered, false))
    |> assign(:snmp_traps_loading, connected?(socket))
    |> assign(:snmp_traps_request_ref, request_ref)
    |> assign(:snmp_traps_cursor, cursor)
    |> assign(:has_snmp_traps, true)
    |> maybe_start_snmp_traps_async(uid, request_ref, srql_module, scope, cursor, opts)
  end

  defp maybe_reset_snmp_traps(socket, true), do: socket

  defp maybe_reset_snmp_traps(socket, false) do
    socket
    |> assign(:device_snmp_traps, [])
    |> assign(:snmp_traps_pagination, %{})
    |> assign(:snmp_traps_error, nil)
  end

  defp maybe_start_snmp_traps_async(socket, uid, request_ref, srql_module, scope, cursor, opts) do
    if connected?(socket) do
      logs_limit = Keyword.fetch!(opts, :logs_limit)
      identities = device_log_identities(socket)

      start_async(socket, {:device_snmp_traps, uid, request_ref}, fn ->
        SnmpTrapData.load_snmp_traps(srql_module, uid, scope, cursor, logs_limit, identities)
      end)
    else
      socket
    end
  end

  def begin_interface_metrics_refresh(socket, uid, srql_module, opts \\ []) do
    pending_ref = Map.get(socket.assigns, :interface_metrics_request_ref)

    cond do
      not connected?(socket) ->
        socket

      is_reference(pending_ref) and not Keyword.get(opts, :force, false) ->
        # A chart batch can outlast the device refresh interval. Keep its
        # request reference so broadcasts cannot continually discard its result.
        socket

      true ->
        socket
        |> cancel_gnmi_live_refresh()
        |> cancel_interface_metrics_refresh(uid, pending_ref)
        |> start_interface_metrics_refresh(uid, srql_module)
    end
  end

  def finish_interface_metrics_refresh(socket, uid, request_ref, metrics) do
    if uid == socket.assigns.device_uid and
         request_ref == socket.assigns.interface_metrics_request_ref do
      socket
      |> assign(:interface_metrics, metrics)
      |> assign(:interface_metrics_loading, false)
      |> assign(:interface_metrics_request_ref, nil)
      |> schedule_gnmi_live_refresh()
    else
      socket
    end
  end

  def gnmi_streaming_active?(interfaces, favorited \\ MapSet.new()) do
    InterfaceData.gnmi_charts_active?(interfaces, favorited)
  end

  def schedule_gnmi_live_refresh(socket) do
    socket = cancel_gnmi_live_refresh(socket)

    if connected?(socket) and
         socket.assigns[:active_tab] == "interfaces" and
         gnmi_streaming_active?(socket.assigns[:network_interfaces], socket.assigns[:favorited_interfaces]) do
      timer =
        Process.send_after(
          self(),
          {:refresh_gnmi_interface_metrics, socket.assigns.device_uid},
          @gnmi_live_refresh_ms
        )

      assign(socket, :gnmi_metrics_refresh_timer, timer)
    else
      socket
    end
  end

  def cancel_gnmi_live_refresh(socket) do
    case Map.get(socket.assigns, :gnmi_metrics_refresh_timer) do
      timer when is_reference(timer) ->
        Process.cancel_timer(timer)
        assign(socket, :gnmi_metrics_refresh_timer, nil)

      _ ->
        socket
    end
  end

  defp cancel_interface_metrics_refresh(socket, uid, request_ref) when is_reference(request_ref) do
    cancel_async(socket, {:interface_metrics, uid, request_ref})
  end

  defp cancel_interface_metrics_refresh(socket, _uid, _request_ref), do: socket

  defp start_interface_metrics_refresh(socket, uid, srql_module) do
    scope = socket.assigns.current_scope
    request_ref = make_ref()
    favorited = socket.assigns.favorited_interfaces
    metrics_enabled = socket.assigns.metrics_enabled_interfaces
    interfaces = socket.assigns.network_interfaces

    time_range =
      if gnmi_streaming_active?(interfaces, favorited) do
        Map.get(socket.assigns, :interface_metrics_time_range)
      end

    # Keep already-rendered favorited metrics visible during background refresh.
    metrics_loading? = is_nil(socket.assigns.interface_metrics)

    socket
    |> assign(:interface_metrics_loading, metrics_loading?)
    |> assign(:interface_metrics_request_ref, request_ref)
    |> start_async({:interface_metrics, uid, request_ref}, fn ->
      InterfaceData.load_interface_metrics(
        srql_module,
        uid,
        favorited,
        metrics_enabled,
        interfaces,
        scope,
        time_range: time_range
      )
    end)
  end

  defp maybe_reload_interfaces_for_active_tab(socket, "interfaces", uid, srql_module) do
    cond do
      reload_interfaces?(socket.assigns) ->
        begin_interfaces_load(socket, uid, srql_module)

      socket.assigns.interfaces_loading ->
        socket

      is_nil(socket.assigns[:interface_metrics]) or
        socket.assigns[:active_tab] != "interfaces" or
          (gnmi_streaming_active?(
             socket.assigns[:network_interfaces],
             socket.assigns[:favorited_interfaces]
           ) and
             is_nil(socket.assigns[:gnmi_metrics_refresh_timer])) ->
        begin_interface_metrics_refresh(socket, uid, srql_module)

      true ->
        socket
    end
  end

  defp maybe_reload_interfaces_for_active_tab(socket, _active_tab, _uid, _srql_module) do
    cancel_gnmi_live_refresh(socket)
  end

  defp begin_interfaces_load(socket, uid, srql_module) do
    scope = socket.assigns.current_scope
    request_ref = make_ref()
    device_row = Map.get(socket.assigns, :device_row)

    if connected?(socket) do
      socket
      |> assign(:network_interfaces, [])
      |> assign(:interfaces_error, nil)
      |> assign(:interface_metrics, nil)
      |> assign(:interfaces_loading, true)
      |> assign(:interface_availability, :checking)
      |> assign(:has_ifaces, true)
      |> assign(:interfaces_request_ref, request_ref)
      |> start_async({:device_interfaces, uid, request_ref}, fn ->
        {network_interfaces, interfaces_error} =
          InterfaceData.load_interfaces(srql_module, uid, scope)

        interface_settings = InterfaceData.load_interface_settings(scope, uid)

        network_interfaces =
          network_interfaces
          |> InterfaceData.filter_interfaces_for_display(device_row)
          |> InterfaceData.apply_interface_settings(interface_settings.by_uid)

        %{
          network_interfaces: network_interfaces,
          interfaces_error: interfaces_error,
          favorited_interfaces: interface_settings.favorited,
          metrics_enabled_interfaces: InterfaceData.metrics_enabled_uids(network_interfaces)
        }
      end)
    else
      socket
    end
  end

  defp begin_flows_load(socket, uid, cursor, srql_module, opts) do
    scope = socket.assigns.current_scope
    request_ref = make_ref()
    flows_limit = Keyword.fetch!(opts, :flows_limit)

    if connected?(socket) do
      socket
      |> assign(:device_flows, [])
      |> assign(:flows_error, nil)
      |> assign(:flows_pagination, %{})
      |> assign(:flows_loading, true)
      |> assign(:flow_availability, :checking)
      |> assign(:has_flows, true)
      |> assign(:flows_request_ref, request_ref)
      |> start_async({:device_flows, uid, request_ref}, fn ->
        FlowData.load_flows(srql_module, uid, scope, cursor, flows_limit)
      end)
    else
      socket
    end
  end

  defp maybe_reload_profiles_for_active_tab(socket, "profiles", uid) do
    scope = socket.assigns.current_scope
    {profile_info, available_profiles} = SysmonProfileData.load_profile_info(scope, uid)

    socket
    |> assign(:sysmon_profile_info, profile_info)
    |> assign(:available_profiles, available_profiles)
  end

  defp maybe_reload_profiles_for_active_tab(socket, _active_tab, _uid), do: socket

  defp get_device_ip(results) do
    case List.first(Enum.filter(results, &is_map/1)) do
      nil -> nil
      row -> Map.get(row, "ip")
    end
  end

  defp device_log_row(socket) do
    results = socket.assigns[:results] || []
    Map.get(socket.assigns, :device_row) || List.first(results)
  end

  defp device_log_identities(socket) do
    results = socket.assigns[:results] || []
    SnmpTrapData.device_identities(get_device_ip(results), device_log_row(socket))
  end

  defp device_log_hostnames(socket) do
    socket |> device_log_row() |> QueryData.device_hostnames()
  end
end
