defmodule ServiceRadarWebNGWeb.RoutingLive.Index do
  @moduledoc """
  Fleet-wide Control Plane Routing observability LiveView (`/routing`, `/routing/:tab`).

  Tabs:
  - `bgp`   — Unified BGP Peering Monitor (`bmp > gnmi > snmp` source badge)
  - `igp`   — IS-IS, OSPF, and OSPFv3 neighbor adjacencies
  - `bfd`   — BFD Session Monitor with flapping alerts and flap counts
  - `l2vpn` — VPLS, VPWS, SPBM, and VRF transport inventory with MAC FDB utilization
  """

  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadar.Identity.RBAC, as: CoreRBAC
  alias ServiceRadar.Routing.Queries

  @valid_tabs ~w(bgp igp bfd l2vpn)

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Routing Control Plane")
     |> assign(:active_tab, "bgp")
     |> assign(:flapping_only, false)
     |> assign(:bgp_peers, [])
     |> assign(:igp_adjacencies, [])
     |> assign(:bfd_sessions, [])
     |> assign(:l2vpn_services, [])
     |> assign(:authorized?, authorized?(socket.assigns[:current_scope]))}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    tab = if params["tab"] in @valid_tabs, do: params["tab"], else: "bgp"
    flapping_only = params["flapping"] in ["true", "1"]

    socket =
      socket
      |> assign(:active_tab, tab)
      |> assign(:flapping_only, flapping_only)
      |> maybe_load_tab(tab, flapping_only)

    {:noreply, socket}
  end

  @impl true
  def handle_event("toggle_flapping", _params, socket) do
    next = !socket.assigns.flapping_only
    {:noreply, push_patch(socket, to: ~p"/routing/bfd?flapping=#{next}")}
  end

  defp maybe_load_tab(socket, tab, flapping_only) do
    if connected?(socket) and socket.assigns.authorized? do
      safe_load(socket, tab, flapping_only)
    else
      socket
    end
  end

  defp safe_load(socket, "bgp", _), do: assign(socket, :bgp_peers, Queries.list_bgp_peers(%{limit: 200}))
  defp safe_load(socket, "igp", _), do: assign(socket, :igp_adjacencies, Queries.list_igp_adjacencies(%{limit: 200}))

  defp safe_load(socket, "bfd", flapping_only) do
    filters = if flapping_only, do: %{flapping: true, limit: 200}, else: %{limit: 200}
    assign(socket, :bfd_sessions, Queries.list_bfd_sessions(filters))
  end

  defp safe_load(socket, "l2vpn", _), do: assign(socket, :l2vpn_services, Queries.list_l2vpn_services(%{limit: 200}))

  defp authorized?(%{permissions: %MapSet{} = perms}) do
    CoreRBAC.Catalog.holds?(perms, "observability.events.view")
  end

  defp authorized?(%{user: user}) when not is_nil(user) do
    CoreRBAC.Catalog.holds?(CoreRBAC.permissions_for_user(user), "observability.events.view")
  end

  defp authorized?(_), do: false

  defp source_badge_class("bmp"), do: "bg-emerald-500/15 text-emerald-700 border-emerald-500/30"
  defp source_badge_class("gnmi"), do: "bg-sky-500/15 text-sky-700 border-sky-500/30"
  defp source_badge_class(_), do: "bg-amber-500/15 text-amber-700 border-amber-500/30"

  defp state_badge_class(state) when state in ["established", "up", "full"],
    do: "bg-emerald-500/15 text-emerald-700 border-emerald-500/30"

  defp state_badge_class(state) when state in ["down", "failed", "adminDown"],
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
              <.bgp_table peers={@bgp_peers} />
            <% "igp" -> %>
              <.igp_table adjacencies={@igp_adjacencies} />
            <% "bfd" -> %>
              <.bfd_table sessions={@bfd_sessions} flapping_only={@flapping_only} />
            <% "l2vpn" -> %>
              <.l2vpn_table services={@l2vpn_services} />
          <% end %>
        <% end %>
      </div>
    </Layouts.app>
    """
  end

  attr :peers, :list, required: true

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
            <th class="px-4 py-3">Prefixes Rx/Tx</th>
            <th class="px-4 py-3">Updates In/Out</th>
            <th class="px-4 py-3">Uptime</th>
          </tr>
        </thead>
        <tbody class="divide-y divide-sr-line text-sr-ink">
          <tr :if={@peers == []}>
            <td colspan="9" class="px-4 py-8 text-center text-sr-muted">
              No BGP peers observed yet.
            </td>
          </tr>
          <tr :for={peer <- @peers} class="hover:bg-sr-line/20 transition">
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
            <td class="px-4 py-3 font-mono text-xs">
              {peer.prefixes_received} / {peer.prefixes_advertised}
            </td>
            <td class="px-4 py-3 font-mono text-xs">{peer.updates_in} / {peer.updates_out}</td>
            <td class="px-4 py-3 text-sr-muted">{format_uptime(peer.uptime_seconds)}</td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  attr :adjacencies, :list, required: true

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
        <tbody class="divide-y divide-sr-line text-sr-ink">
          <tr :if={@adjacencies == []}>
            <td colspan="7" class="px-4 py-8 text-center text-sr-muted">
              No IS-IS or OSPF adjacencies observed yet.
            </td>
          </tr>
          <tr :for={adj <- @adjacencies} class="hover:bg-sr-line/20 transition">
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

  attr :sessions, :list, required: true
  attr :flapping_only, :boolean, required: true

  defp bfd_table(assigns) do
    ~H"""
    <div id="routing-bfd-panel" class="space-y-3">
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
              <th class="px-4 py-3">Health</th>
            </tr>
          </thead>
          <tbody class="divide-y divide-sr-line text-sr-ink">
            <tr :if={@sessions == []}>
              <td colspan="6" class="px-4 py-8 text-center text-sr-muted">
                No BFD sessions match the current filter.
              </td>
            </tr>
            <tr :for={sess <- @sessions} class="hover:bg-sr-line/20 transition">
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

  attr :services, :list, required: true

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
            <th class="px-4 py-3">MAC FDB Utilization</th>
          </tr>
        </thead>
        <tbody class="divide-y divide-sr-line text-sr-ink">
          <tr :if={@services == []}>
            <td colspan="6" class="px-4 py-8 text-center text-sr-muted">
              No L2VPN or VRF services observed yet.
            </td>
          </tr>
          <tr :for={svc <- @services} class="hover:bg-sr-line/20 transition">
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
