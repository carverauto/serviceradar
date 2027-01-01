defmodule ServiceRadarWebNGWeb.RoutingLive.Index do
  @moduledoc """
  Fleet-wide Control Plane Routing observability LiveView (`/routing`, `/routing/:tab`).

  Tabs:
  - `bgp`   — Unified BGP Peering Monitor (`bmp > gnmi > snmp` source badge, address families, update sparklines)
  - `igp`   — IS-IS, OSPF, and OSPFv3 neighbor adjacencies
  - `bfd`   — BFD Session Monitor with device/OS health breakdown, flapping alerts, and multi-period state graphs
  - `l2vpn` — VPLS, VPWS, SPBM, and VRF transport inventory with attachment circuits and MAC FDB utilization
  """

  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadar.Routing.Queries
  alias ServiceRadarWebNG.RBAC

  @valid_tabs ~w(bgp igp bfd l2vpn)
  @page_size 100

  @impl true
  def mount(_params, _session, socket) do
    authorized? = RBAC.can?(socket.assigns[:current_scope], "observability.events.view")

    {:ok,
     socket
     |> assign(:page_title, "Routing Control Plane")
     |> assign(:active_tab, "bgp")
     |> assign(:flapping_only, false)
     |> assign(:page, 1)
     |> assign(:has_next_page, false)
     |> assign(:row_count, 0)
     |> assign(:bgp_sparklines, %{})
     |> assign(:bfd_summary, %{totals: %{total: 0, up: 0, down: 0, flapping: 0}, by_os: [], periods: []})
     |> assign(:authorized?, authorized?)
     |> stream(:bgp_peers, [])
     |> stream(:igp_adjacencies, [])
     |> stream(:bfd_sessions, [])
     |> stream(:l2vpn_services, [])}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    tab = if params["tab"] in @valid_tabs, do: params["tab"], else: "bgp"
    flapping_only = params["flapping"] in ["true", "1"]
    page = parse_page(params["page"])

    socket =
      socket
      |> assign(:active_tab, tab)
      |> assign(:flapping_only, flapping_only)
      |> assign(:page, page)
      |> maybe_load_tab(tab, flapping_only, page)

    {:noreply, socket}
  end

  @impl true
  def handle_event("toggle_flapping", _params, socket) do
    next = !socket.assigns.flapping_only
    {:noreply, push_patch(socket, to: ~p"/routing/bfd?flapping=#{next}&page=1")}
  end

  def handle_event("paginate", %{"page" => raw_page}, socket) do
    page = parse_page(raw_page)
    tab = socket.assigns.active_tab

    path =
      if tab == "bfd" and socket.assigns.flapping_only do
        ~p"/routing/bfd?flapping=true&page=#{page}"
      else
        ~p"/routing/#{tab}?page=#{page}"
      end

    {:noreply, push_patch(socket, to: path)}
  end

  defp maybe_load_tab(socket, tab, flapping_only, page) do
    if connected?(socket) and socket.assigns.authorized? do
      safe_load(socket, tab, flapping_only, page)
    else
      socket
    end
  end

  defp safe_load(socket, "bgp", _flapping_only, page) do
    offset = (page - 1) * @page_size
    rows = Queries.list_bgp_peers(%{limit: @page_size + 1, offset: offset})
    {page_rows, has_next?} = split_page(rows)
    sparklines = Queries.bgp_update_sparklines(page_rows)

    socket
    |> assign(:bgp_sparklines, sparklines)
    |> assign(:row_count, length(page_rows))
    |> assign(:has_next_page, has_next?)
    |> stream(:bgp_peers, page_rows, reset: true)
  end

  defp safe_load(socket, "igp", _flapping_only, page) do
    offset = (page - 1) * @page_size
    rows = Queries.list_igp_adjacencies(%{limit: @page_size + 1, offset: offset})
    {page_rows, has_next?} = split_page(rows)

    socket
    |> assign(:row_count, length(page_rows))
    |> assign(:has_next_page, has_next?)
    |> stream(:igp_adjacencies, page_rows, reset: true)
  end

  defp safe_load(socket, "bfd", flapping_only, page) do
    offset = (page - 1) * @page_size
    base = %{limit: @page_size + 1, offset: offset}
    summary_filters = if flapping_only, do: %{flapping: true}, else: %{}
    filters = Map.merge(base, summary_filters)
    rows = Queries.list_bfd_sessions(filters)
    {page_rows, has_next?} = split_page(rows)
    timelines = Queries.bfd_session_timelines(page_rows)
    empty = Queries.empty_bfd_periods()

    enriched_rows =
      Enum.map(page_rows, fn sess ->
        Map.put(sess, :timeline, Map.get(timelines, Queries.bfd_session_key(sess), empty))
      end)

    socket
    |> assign(:bfd_summary, Queries.bfd_health_summary(summary_filters))
    |> assign(:row_count, length(enriched_rows))
    |> assign(:has_next_page, has_next?)
    |> stream(:bfd_sessions, enriched_rows, reset: true)
  end

  defp safe_load(socket, "l2vpn", _flapping_only, page) do
    offset = (page - 1) * @page_size
    rows = Queries.list_l2vpn_services(%{limit: @page_size + 1, offset: offset})
    {page_rows, has_next?} = split_page(rows)

    socket
    |> assign(:row_count, length(page_rows))
    |> assign(:has_next_page, has_next?)
    |> stream(:l2vpn_services, page_rows, reset: true)
  end

  defp split_page(rows) do
    if length(rows) > @page_size do
      {Enum.take(rows, @page_size), true}
    else
      {rows, false}
    end
  end

  defp parse_page(raw) when is_binary(raw) do
    case Integer.parse(String.trim(raw)) do
      {n, ""} when n > 0 -> n
      _ -> 1
    end
  end

  defp parse_page(n) when is_integer(n) and n > 0, do: n
  defp parse_page(_), do: 1

  defp source_badge_class("bmp"), do: "bg-emerald-500/15 text-emerald-700 border-emerald-500/30"
  defp source_badge_class("gnmi"), do: "bg-sky-500/15 text-sky-700 border-sky-500/30"
  defp source_badge_class(_), do: "bg-amber-500/15 text-amber-700 border-amber-500/30"

  defp state_badge_class(state) when state in ["established", "up", "full"],
    do: "bg-emerald-500/15 text-emerald-700 border-emerald-500/30"

  defp state_badge_class(state) when state in ["down", "failed", "admindown", "failing"],
    do: "bg-rose-500/15 text-rose-700 border-rose-500/30"

  defp state_badge_class(_), do: "bg-amber-500/15 text-amber-700 border-amber-500/30"

  defp format_uptime(seconds) when is_integer(seconds) and seconds >= 0 do
    days = div(seconds, 86_400)
    hours = div(rem(seconds, 86_400), 3_600)
    mins = div(rem(seconds, 3_600), 60)

    cond do
      days > 0 -> "#{days}d #{hours}h"
      hours > 0 -> "#{hours}h #{mins}m"
      true -> "#{mins}m"
    end
  end

  defp format_uptime(_), do: "-"

  defp address_family_labels(af) when is_map(af) and map_size(af) > 0 do
    af
    |> Enum.sort_by(fn {k, _} -> to_string(k) end)
    |> Enum.map(fn
      {k, %{"prefixes" => n}} -> "#{k} (#{n})"
      {k, %{prefixes: n}} -> "#{k} (#{n})"
      {k, n} when is_integer(n) -> "#{k} (#{n})"
      {k, _} -> to_string(k)
    end)
  end

  defp address_family_labels(_), do: []

  defp sparkline_points(values) when is_list(values) and length(values) >= 2 do
    max_val = Enum.max(values)
    denom = if max_val > 0, do: max_val, else: 1.0
    step = 56.0 / max(length(values) - 1, 1)

    values
    |> Enum.with_index()
    |> Enum.map_join(" ", fn {val, idx} ->
      x = Float.round(2.0 + idx * step, 1)
      y = Float.round(18.0 - val / denom * 14.0, 1)
      "#{x},#{y}"
    end)
  end

  defp sparkline_points(_), do: nil

  defp period_up_pct(%{up: up, down: down}) when up + down > 0 do
    Float.round(up / (up + down) * 100.0, 1)
  end

  defp period_up_pct(_), do: 0.0

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div id="routing-control-plane" class="space-y-6">
        <div class="flex flex-wrap items-center justify-between gap-4 border-b border-sr-line pb-4">
          <div>
            <h1 class="text-2xl font-semibold tracking-tight text-sr-ink">
              Routing Control Plane
            </h1>
            <p class="mt-1 text-sm text-sr-muted">
              Unified BGP peering (BMP &gt; gNMI &gt; SNMP), IS-IS/OSPF adjacencies, BFD flap monitoring, and L2VPN/VRF inventory.
            </p>
          </div>
          <nav
            id="routing-tabs"
            class="flex items-center gap-1 rounded-sr-control border border-sr-line bg-sr-surface p-1"
          >
            <.link
              :for={
                {tab, label} <- [
                  {"bgp", "BGP"},
                  {"igp", "IS-IS & OSPF"},
                  {"bfd", "BFD"},
                  {"l2vpn", "L2VPN & VRF"}
                ]
              }
              id={"routing-tab-#{tab}"}
              patch={~p"/routing/#{tab}"}
              class={[
                "rounded-sr-control px-3 py-1.5 text-sm font-medium transition",
                @active_tab == tab && "bg-sr-brand text-white shadow-sr-button",
                @active_tab != tab && "text-sr-muted hover:text-sr-ink"
              ]}
            >
              {label}
            </.link>
          </nav>
        </div>

        <%= if not @authorized? do %>
          <div
            id="routing-unauthorized"
            class="rounded-sr-control border border-sr-line bg-sr-surface p-6 text-sm text-sr-muted"
          >
            Permission <code>observability.events.view</code>
            is required to view routing control-plane telemetry.
          </div>
        <% else %>
          <%= case @active_tab do %>
            <% "bgp" -> %>
              <.bgp_table
                peers={@streams.bgp_peers}
                sparklines={@bgp_sparklines}
              />
            <% "igp" -> %>
              <.igp_table adjacencies={@streams.igp_adjacencies} />
            <% "bfd" -> %>
              <.bfd_table
                sessions={@streams.bfd_sessions}
                flapping_only={@flapping_only}
                summary={@bfd_summary}
              />
            <% "l2vpn" -> %>
              <.l2vpn_table services={@streams.l2vpn_services} />
          <% end %>

          <.pagination_bar page={@page} has_next_page={@has_next_page} row_count={@row_count} />
        <% end %>
      </div>
    </Layouts.app>
    """
  end

  attr :page, :integer, required: true
  attr :has_next_page, :boolean, required: true
  attr :row_count, :integer, required: true

  defp pagination_bar(assigns) do
    ~H"""
    <div id="routing-pagination" class="flex items-center justify-between text-xs text-sr-muted">
      <span>Page {@page} · Showing {@row_count} row(s)</span>
      <div class="flex items-center gap-2">
        <button
          :if={@page > 1}
          id="routing-prev-page"
          type="button"
          phx-click="paginate"
          phx-value-page={@page - 1}
          class="rounded-sr-control border border-sr-line bg-sr-surface px-3 py-1 text-sr-ink hover:bg-sr-line/30"
        >
          Previous
        </button>
        <button
          :if={@has_next_page}
          id="routing-next-page"
          type="button"
          phx-click="paginate"
          phx-value-page={@page + 1}
          class="rounded-sr-control border border-sr-line bg-sr-surface px-3 py-1 text-sr-ink hover:bg-sr-line/30"
        >
          Next
        </button>
      </div>
    </div>
    """
  end

  attr :peers, :any, required: true
  attr :sparklines, :map, required: true

  defp bgp_table(assigns) do
    ~H"""
    <div
      id="routing-bgp-panel"
      class="overflow-x-auto rounded-sr-control border border-sr-line bg-sr-surface"
    >
      <table class="min-w-full divide-y divide-sr-line text-sm">
        <thead class="bg-sr-surface/70 text-left text-xs uppercase tracking-wider text-sr-muted">
          <tr>
            <th class="px-4 py-3">Device</th>
            <th class="px-4 py-3">VRF</th>
            <th class="px-4 py-3">Peer IP</th>
            <th class="px-4 py-3">Remote ASN</th>
            <th class="px-4 py-3">State</th>
            <th class="px-4 py-3">Source</th>
            <th class="px-4 py-3">Address Families</th>
            <th class="px-4 py-3">Prefixes Rx/Tx</th>
            <th class="px-4 py-3">Updates &amp; Activity</th>
            <th class="px-4 py-3">Uptime</th>
          </tr>
        </thead>
        <tbody
          id="routing-bgp-rows"
          phx-update="stream"
          class="divide-y divide-sr-line text-sr-ink"
        >
          <tr id="routing-bgp-empty" class="hidden only:table-row">
            <td colspan="10" class="px-4 py-8 text-center text-sr-muted">
              No BGP peers observed yet.
            </td>
          </tr>
          <tr :for={{dom_id, peer} <- @peers} id={dom_id} class="hover:bg-sr-line/20 transition">
            <td class="px-4 py-3 font-mono text-xs">{peer.device_uid}</td>
            <td class="px-4 py-3">{peer.vrf}</td>
            <td class="px-4 py-3 font-mono text-xs">{peer.peer_ip}</td>
            <td class="px-4 py-3 font-mono text-xs">AS{peer.remote_asn || "-"}</td>
            <td class="px-4 py-3">
              <span class={[
                "inline-flex items-center rounded-full border px-2 py-0.5 text-xs font-medium",
                state_badge_class(peer.state)
              ]}>
                {peer.state}
              </span>
            </td>
            <td class="px-4 py-3">
              <span class={[
                "inline-flex items-center rounded-full border px-2 py-0.5 text-xs font-medium uppercase",
                source_badge_class(peer.source)
              ]}>
                {peer.source}
              </span>
            </td>
            <td class="px-4 py-3">
              <div class="flex flex-wrap gap-1">
                <span
                  :for={label <- address_family_labels(peer.address_families)}
                  class="rounded border border-sr-line bg-sr-line/20 px-1.5 py-0.5 font-mono text-[11px]"
                >
                  {label}
                </span>
                <span
                  :if={address_family_labels(peer.address_families) == []}
                  class="text-xs text-sr-muted"
                >
                  -
                </span>
              </div>
            </td>
            <td class="px-4 py-3 font-mono text-xs">
              {peer.prefixes_received} / {peer.prefixes_advertised}
            </td>
            <td class="px-4 py-3">
              <div class="flex items-center gap-2">
                <span class="font-mono text-xs">{peer.updates_in} / {peer.updates_out}</span>
                <% points =
                  sparkline_points(Map.get(@sparklines, {peer.device_uid, peer.vrf, peer.peer_ip})) %>
                <svg
                  :if={points}
                  viewBox="0 0 60 20"
                  class="h-5 w-16 text-sr-brand"
                  aria-label="BGP update sparkline"
                >
                  <polyline fill="none" stroke="currentColor" stroke-width="1.5" points={points} />
                </svg>
              </div>
            </td>
            <td class="px-4 py-3 text-sr-muted">{format_uptime(peer.uptime_seconds)}</td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  attr :adjacencies, :any, required: true

  defp igp_table(assigns) do
    ~H"""
    <div
      id="routing-igp-panel"
      class="overflow-x-auto rounded-sr-control border border-sr-line bg-sr-surface"
    >
      <table class="min-w-full divide-y divide-sr-line text-sm">
        <thead class="bg-sr-surface/70 text-left text-xs uppercase tracking-wider text-sr-muted">
          <tr>
            <th class="px-4 py-3">Device</th>
            <th class="px-4 py-3">Protocol</th>
            <th class="px-4 py-3">Level / Area</th>
            <th class="px-4 py-3">Interface</th>
            <th class="px-4 py-3">Neighbor</th>
            <th class="px-4 py-3">State</th>
            <th class="px-4 py-3">Uptime</th>
          </tr>
        </thead>
        <tbody
          id="routing-igp-rows"
          phx-update="stream"
          class="divide-y divide-sr-line text-sr-ink"
        >
          <tr id="routing-igp-empty" class="hidden only:table-row">
            <td colspan="7" class="px-4 py-8 text-center text-sr-muted">
              No IS-IS or OSPF adjacencies observed yet.
            </td>
          </tr>
          <tr :for={{dom_id, adj} <- @adjacencies} id={dom_id} class="hover:bg-sr-line/20 transition">
            <td class="px-4 py-3 font-mono text-xs">{adj.device_uid}</td>
            <td class="px-4 py-3 uppercase font-medium">{adj.protocol}</td>
            <td class="px-4 py-3">{adj.level_or_area}</td>
            <td class="px-4 py-3 font-mono text-xs">{adj.interface_name}</td>
            <td class="px-4 py-3 font-mono text-xs">{adj.neighbor_ip || adj.neighbor_id}</td>
            <td class="px-4 py-3">
              <span class={[
                "inline-flex items-center rounded-full border px-2 py-0.5 text-xs font-medium",
                state_badge_class(adj.state)
              ]}>
                {adj.state}
              </span>
            </td>
            <td class="px-4 py-3 text-sr-muted">{format_uptime(adj.uptime_seconds)}</td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  attr :sessions, :any, required: true
  attr :flapping_only, :boolean, required: true
  attr :summary, :map, required: true

  defp bfd_table(assigns) do
    ~H"""
    <div id="routing-bfd-panel" class="space-y-4">
      <div id="bfd-health-summary" class="grid gap-4 md:grid-cols-2">
        <div class="rounded-sr-control border border-sr-line bg-sr-surface p-4 space-y-3">
          <h2 class="text-xs font-semibold uppercase tracking-wider text-sr-muted">
            Device / OS BFD Health Breakdown
          </h2>
          <div :if={@summary.by_os == []} class="text-xs text-sr-muted">
            No BFD sessions collected yet.
          </div>
          <div :for={row <- @summary.by_os} class="flex items-center justify-between text-xs">
            <span class="font-medium text-sr-ink">{row.os_name}</span>
            <div class="flex items-center gap-2 font-mono">
              <span class="text-emerald-700">{row.up} up</span>
              <span class="text-rose-700">{row.down} down</span>
              <span :if={row.flapping > 0} class="text-amber-700">{row.flapping} flapping</span>
            </div>
          </div>
        </div>

        <div class="rounded-sr-control border border-sr-line bg-sr-surface p-4 space-y-3">
          <h2 class="text-xs font-semibold uppercase tracking-wider text-sr-muted">
            Multi-Period Session State (1h / 24h / 7d)
          </h2>
          <div :for={period <- @summary.periods} class="space-y-1 text-xs">
            <div class="flex items-center justify-between">
              <span class="font-mono font-medium text-sr-ink">{period.period}</span>
              <span class="text-sr-muted">
                {period.up} up · {period.down} down · {period.flaps} flap(s)
              </span>
            </div>
            <div class={[
              "h-2 w-full overflow-hidden rounded-full",
              if(period.up + period.down > 0, do: "bg-rose-500/30", else: "bg-sr-line/40")
            ]}>
              <div
                class="h-full bg-emerald-500"
                style={"width: #{period_up_pct(period)}%"}
              />
            </div>
          </div>
        </div>
      </div>

      <div class="flex items-center justify-end">
        <button
          id="bfd-flapping-filter"
          type="button"
          phx-click="toggle_flapping"
          class={[
            "rounded-sr-control border px-3 py-1.5 text-xs font-medium transition",
            @flapping_only && "border-rose-500/40 bg-rose-500/15 text-rose-700",
            !@flapping_only && "border-sr-line bg-sr-surface text-sr-muted hover:text-sr-ink"
          ]}
        >
          {if(@flapping_only, do: "Showing Flapping Only", else: "Filter Flapping Sessions")}
        </button>
      </div>
      <div class="overflow-x-auto rounded-sr-control border border-sr-line bg-sr-surface">
        <table class="min-w-full divide-y divide-sr-line text-sm">
          <thead class="bg-sr-surface/70 text-left text-xs uppercase tracking-wider text-sr-muted">
            <tr>
              <th class="px-4 py-3">Device</th>
              <th class="px-4 py-3">Remote IP</th>
              <th class="px-4 py-3">Interface</th>
              <th class="px-4 py-3">State</th>
              <th class="px-4 py-3">Flaps (1h / 24h)</th>
              <th class="px-4 py-3">Timeline (1h / 24h / 7d)</th>
              <th class="px-4 py-3">Health</th>
            </tr>
          </thead>
          <tbody
            id="routing-bfd-rows"
            phx-update="stream"
            class="divide-y divide-sr-line text-sr-ink"
          >
            <tr id="routing-bfd-empty" class="hidden only:table-row">
              <td colspan="7" class="px-4 py-8 text-center text-sr-muted">
                No BFD sessions match the current filter.
              </td>
            </tr>
            <tr :for={{dom_id, sess} <- @sessions} id={dom_id} class="hover:bg-sr-line/20 transition">
              <td class="px-4 py-3 font-mono text-xs">{sess.device_uid}</td>
              <td class="px-4 py-3 font-mono text-xs">{sess.remote_ip}</td>
              <td class="px-4 py-3 font-mono text-xs">{sess.interface_name}</td>
              <td class="px-4 py-3">
                <span class={[
                  "inline-flex items-center rounded-full border px-2 py-0.5 text-xs font-medium",
                  state_badge_class(sess.state)
                ]}>
                  {sess.state}
                </span>
              </td>
              <td class="px-4 py-3 font-mono text-xs">{sess.flaps_1h} / {sess.flaps_24h}</td>
              <td class="px-4 py-3">
                <div class="flex flex-col gap-1 min-w-[160px]">
                  <div
                    :for={period <- Map.get(sess, :timeline, [])}
                    class="flex items-center gap-2 text-[11px] font-mono"
                  >
                    <span class="w-6 text-sr-muted">{period.period}</span>
                    <div class={[
                      "h-1.5 flex-1 overflow-hidden rounded-full",
                      if(period.up + period.down > 0, do: "bg-rose-500/30", else: "bg-sr-line/40")
                    ]}>
                      <div
                        class="h-full bg-emerald-500"
                        style={"width: #{period_up_pct(period)}%"}
                      />
                    </div>
                    <span class="text-sr-muted">{period.up}/{period.down} ({period.flaps}f)</span>
                  </div>
                </div>
              </td>
              <td class="px-4 py-3">
                <span
                  :if={sess.is_flapping}
                  class="inline-flex items-center rounded-full border border-rose-500/40 bg-rose-500/15 px-2 py-0.5 text-xs font-medium text-rose-700"
                >
                  Flapping
                </span>
                <span :if={!sess.is_flapping} class="text-xs text-sr-muted">Stable</span>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </div>
    """
  end

  attr :services, :any, required: true

  defp l2vpn_table(assigns) do
    ~H"""
    <div
      id="routing-l2vpn-panel"
      class="overflow-x-auto rounded-sr-control border border-sr-line bg-sr-surface"
    >
      <table class="min-w-full divide-y divide-sr-line text-sm">
        <thead class="bg-sr-surface/70 text-left text-xs uppercase tracking-wider text-sr-muted">
          <tr>
            <th class="px-4 py-3">Device</th>
            <th class="px-4 py-3">Type</th>
            <th class="px-4 py-3">Service Name</th>
            <th class="px-4 py-3">State</th>
            <th class="px-4 py-3">PE Count</th>
            <th class="px-4 py-3">Attachment Circuits</th>
            <th class="px-4 py-3">MAC FDB Utilization</th>
          </tr>
        </thead>
        <tbody
          id="routing-l2vpn-rows"
          phx-update="stream"
          class="divide-y divide-sr-line text-sr-ink"
        >
          <tr id="routing-l2vpn-empty" class="hidden only:table-row">
            <td colspan="7" class="px-4 py-8 text-center text-sr-muted">
              No L2VPN or VRF services observed yet.
            </td>
          </tr>
          <tr :for={{dom_id, svc} <- @services} id={dom_id} class="hover:bg-sr-line/20 transition">
            <td class="px-4 py-3 font-mono text-xs">{svc.device_uid}</td>
            <td class="px-4 py-3 uppercase font-medium">{svc.service_type}</td>
            <td class="px-4 py-3 font-medium">{svc.service_name}</td>
            <td class="px-4 py-3">
              <span class={[
                "inline-flex items-center rounded-full border px-2 py-0.5 text-xs font-medium",
                state_badge_class(svc.oper_state)
              ]}>
                {svc.oper_state}
              </span>
            </td>
            <td class="px-4 py-3 font-mono text-xs">{svc.pe_count}</td>
            <td class="px-4 py-3">
              <div class="flex flex-wrap gap-1">
                <span
                  :for={ac <- svc.attachment_circuits || []}
                  class="rounded border border-sr-line bg-sr-line/20 px-1.5 py-0.5 font-mono text-[11px]"
                >
                  {ac["interface_name"] || ac[:interface_name] || ac["peer_ip"] || ac[:peer_ip] ||
                    "circuit"}
                </span>
                <span :if={(svc.attachment_circuits || []) == []} class="text-xs text-sr-muted">-</span>
              </div>
            </td>
            <td class="px-4 py-3">
              <div class="flex items-center gap-2">
                <span class="font-mono text-xs">
                  {svc.mac_fdb_count}{if(svc.mac_fdb_limit, do: " / #{svc.mac_fdb_limit}", else: "")}
                </span>
                <span :if={svc.mac_fdb_utilization_pct} class="text-xs text-sr-muted">
                  ({svc.mac_fdb_utilization_pct}%)
                </span>
              </div>
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end
end
