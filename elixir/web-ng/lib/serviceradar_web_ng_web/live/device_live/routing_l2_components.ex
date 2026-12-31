defmodule ServiceRadarWebNGWeb.DeviceLive.RoutingL2Components do
  @moduledoc """
  Reusable per-device UI components for:
  - Inline linked LAG / Port-Channel member badges on Device Ports rows
  - Device Routing tab (BGP, IS-IS/OSPF, BFD, L2VPN)
  - Device L2 Switching sub-tabs (VLANs, STP, ARP/NDP, FDB, Neighbours)
  """

  use ServiceRadarWebNGWeb, :html

  attr :members, :list, default: []
  attr :device_uid, :string, default: nil
  attr :interface_uid_by_name, :map, default: %{}

  @doc "Renders inline linked member badges for a LAG / Port-Channel row."
  def lag_member_badges(assigns) do
    ~H"""
    <div :if={@members != []} class="mt-1 flex flex-wrap gap-1" data-testid="lag-member-badges">
      <%= for member <- @members do %>
        <% member_name = member.member_if_name %>
        <% member_uid = Map.get(@interface_uid_by_name, member_name) %>
        <%= if is_binary(@device_uid) and is_binary(member_uid) do %>
          <.link
            navigate={~p"/devices/#{@device_uid}/interfaces/#{member_uid}"}
            class="inline-flex items-center rounded-full border border-sr-brand/40 bg-sr-brand/10 px-2 py-0.5 font-mono text-[11px] text-sr-brand hover:underline"
          >
            {member_name}
          </.link>
        <% else %>
          <.link
            :if={is_binary(@device_uid)}
            navigate={~p"/devices/#{@device_uid}?tab=interfaces"}
            class="inline-flex items-center rounded-full border border-sr-line bg-sr-line/30 px-2 py-0.5 font-mono text-[11px] text-sr-ink hover:underline"
          >
            {member_name}
          </.link>
          <span
            :if={!is_binary(@device_uid)}
            class="inline-flex items-center rounded-full border border-sr-line bg-sr-line/30 px-2 py-0.5 font-mono text-[11px] text-sr-ink"
          >
            {member_name}
          </span>
        <% end %>
      <% end %>
    </div>
    """
  end

  attr :subtab, :string, default: "vlans"
  attr :vlans, :list, default: []
  attr :stp_ports, :list, default: []
  attr :arp_entries, :list, default: []
  attr :fdb_entries, :list, default: []
  attr :neighbours, :list, default: []

  @doc "Renders per-device L2 switching sub-tabs (`VLANs`, `STP`, `ARP/NDP`, `FDB`, `Neighbours`)."
  def l2_switching_panel(assigns) do
    ~H"""
    <div id="device-l2-panel" class="space-y-4">
      <div
        id="device-l2-subtabs"
        class="flex flex-wrap items-center gap-2 border-b border-sr-line pb-2 text-xs font-medium"
      >
        <button
          :for={
            {id, label} <- [
              {"vlans", "VLANs"},
              {"stp", "STP"},
              {"arp", "ARP/NDP"},
              {"fdb", "FDB"},
              {"neighbours", "Neighbours"}
            ]
          }
          id={"device-l2-subtab-#{id}"}
          type="button"
          phx-click="switch_l2_subtab"
          phx-value-subtab={id}
          class={[
            "rounded-sr-control px-2.5 py-1 transition",
            @subtab == id && "bg-sr-brand text-white shadow-sr-button",
            @subtab != id && "text-sr-muted hover:text-sr-ink"
          ]}
        >
          {label}
        </button>
      </div>
      <%= case @subtab do %>
        <% "stp" -> %>
          <div class="overflow-x-auto rounded-sr-control border border-sr-line bg-sr-surface">
            <table class="min-w-full divide-y divide-sr-line text-xs">
              <thead class="text-left uppercase text-sr-muted">
                <tr>
                  <th class="px-3 py-2">Port</th>
                  <th class="px-3 py-2">Role</th>
                  <th class="px-3 py-2">State</th>
                  <th class="px-3 py-2">Path Cost</th>
                  <th class="px-3 py-2">Designated Root</th>
                </tr>
              </thead>
              <tbody class="divide-y divide-sr-line">
                <tr :if={@stp_ports == []}>
                  <td colspan="5" class="px-3 py-6 text-center text-sr-muted">
                    No STP ports persisted.
                  </td>
                </tr>
                <tr :for={p <- @stp_ports}>
                  <td class="px-3 py-2 font-mono">{p.if_name}</td>
                  <td class="px-3 py-2">{p.port_role}</td>
                  <td class="px-3 py-2">{p.port_state}</td>
                  <td class="px-3 py-2 font-mono">{p.path_cost || "-"}</td>
                  <td class="px-3 py-2 font-mono">{p.designated_root || "-"}</td>
                </tr>
              </tbody>
            </table>
          </div>
        <% "arp" -> %>
          <div class="overflow-x-auto rounded-sr-control border border-sr-line bg-sr-surface">
            <table class="min-w-full divide-y divide-sr-line text-xs">
              <thead class="text-left uppercase text-sr-muted">
                <tr>
                  <th class="px-3 py-2">IP</th>
                  <th class="px-3 py-2">MAC</th>
                  <th class="px-3 py-2">Interface</th>
                  <th class="px-3 py-2">VLAN</th>
                  <th class="px-3 py-2">Type</th>
                </tr>
              </thead>
              <tbody class="divide-y divide-sr-line">
                <tr :if={@arp_entries == []}>
                  <td colspan="5" class="px-3 py-6 text-center text-sr-muted">
                    No ARP/NDP entries persisted.
                  </td>
                </tr>
                <tr :for={a <- @arp_entries}>
                  <td class="px-3 py-2 font-mono">{a.ip_address}</td>
                  <td class="px-3 py-2 font-mono">{a.mac_address}</td>
                  <td class="px-3 py-2 font-mono">{a.if_name || "-"}</td>
                  <td class="px-3 py-2 font-mono">{a.vlan_id || "-"}</td>
                  <td class="px-3 py-2">{a.entry_type}</td>
                </tr>
              </tbody>
            </table>
          </div>
        <% "fdb" -> %>
          <div class="overflow-x-auto rounded-sr-control border border-sr-line bg-sr-surface">
            <table class="min-w-full divide-y divide-sr-line text-xs">
              <thead class="text-left uppercase text-sr-muted">
                <tr>
                  <th class="px-3 py-2">MAC</th>
                  <th class="px-3 py-2">VLAN</th>
                  <th class="px-3 py-2">Interface</th>
                  <th class="px-3 py-2">Status</th>
                </tr>
              </thead>
              <tbody class="divide-y divide-sr-line">
                <tr :if={@fdb_entries == []}>
                  <td colspan="4" class="px-3 py-6 text-center text-sr-muted">
                    No FDB entries persisted.
                  </td>
                </tr>
                <tr :for={f <- @fdb_entries}>
                  <td class="px-3 py-2 font-mono">{f.mac_address}</td>
                  <td class="px-3 py-2 font-mono">{f.vlan_id}</td>
                  <td class="px-3 py-2 font-mono">{f.if_name}</td>
                  <td class="px-3 py-2">{f.entry_status}</td>
                </tr>
              </tbody>
            </table>
          </div>
        <% "neighbours" -> %>
          <div class="overflow-x-auto rounded-sr-control border border-sr-line bg-sr-surface">
            <table class="min-w-full divide-y divide-sr-line text-xs">
              <thead class="text-left uppercase text-sr-muted">
                <tr>
                  <th class="px-3 py-2">Protocol</th>
                  <th class="px-3 py-2">Local Port</th>
                  <th class="px-3 py-2">Neighbor</th>
                  <th class="px-3 py-2">Remote Port</th>
                  <th class="px-3 py-2">Address</th>
                </tr>
              </thead>
              <tbody class="divide-y divide-sr-line">
                <tr :if={@neighbours == []}>
                  <td colspan="5" class="px-3 py-6 text-center text-sr-muted">
                    No LLDP/CDP/L2 neighbours observed for this device.
                  </td>
                </tr>
                <tr :for={n <- @neighbours}>
                  <td class="px-3 py-2 uppercase">{n.protocol}</td>
                  <td class="px-3 py-2 font-mono">{n.local_if_name || "-"}</td>
                  <td class="px-3 py-2 font-mono">{n.neighbor_name || n.neighbor_id || "-"}</td>
                  <td class="px-3 py-2 font-mono">{n.neighbor_port || "-"}</td>
                  <td class="px-3 py-2 font-mono">{n.neighbor_ip || "-"}</td>
                </tr>
              </tbody>
            </table>
          </div>
        <% _ -> %>
          <div class="overflow-x-auto rounded-sr-control border border-sr-line bg-sr-surface">
            <table class="min-w-full divide-y divide-sr-line text-xs">
              <thead class="text-left uppercase text-sr-muted">
                <tr>
                  <th class="px-3 py-2">VLAN</th>
                  <th class="px-3 py-2">Name</th>
                  <th class="px-3 py-2">Status</th>
                  <th class="px-3 py-2">Tagged</th>
                  <th class="px-3 py-2">Untagged</th>
                </tr>
              </thead>
              <tbody class="divide-y divide-sr-line">
                <tr :if={@vlans == []}>
                  <td colspan="5" class="px-3 py-6 text-center text-sr-muted">No VLANs persisted.</td>
                </tr>
                <tr :for={v <- @vlans}>
                  <td class="px-3 py-2 font-mono">{v.vlan_id}</td>
                  <td class="px-3 py-2">{v.name}</td>
                  <td class="px-3 py-2">{v.status}</td>
                  <td class="px-3 py-2 font-mono">{Enum.join(v.tagged_ports || [], ", ")}</td>
                  <td class="px-3 py-2 font-mono">{Enum.join(v.untagged_ports || [], ", ")}</td>
                </tr>
              </tbody>
            </table>
          </div>
      <% end %>
    </div>
    """
  end

  attr :bgp_peers, :list, default: []
  attr :igp_adjacencies, :list, default: []
  attr :bfd_sessions, :list, default: []
  attr :l2vpn_services, :list, default: []

  @doc "Renders per-device control-plane Routing tab (BGP, IGP, BFD, L2VPN)."
  def device_routing_panel(assigns) do
    ~H"""
    <div id="device-routing-panel" class="space-y-6">
      <section class="rounded-sr-control border border-sr-line bg-sr-surface overflow-x-auto">
        <div class="border-b border-sr-line px-4 py-2.5 text-xs font-semibold uppercase tracking-wider text-sr-muted">
          BGP Peers ({length(@bgp_peers)})
        </div>
        <table class="min-w-full divide-y divide-sr-line text-xs">
          <thead class="text-left uppercase text-sr-muted">
            <tr>
              <th class="px-3 py-2">VRF</th>
              <th class="px-3 py-2">Peer IP</th>
              <th class="px-3 py-2">Remote ASN</th>
              <th class="px-3 py-2">State</th>
              <th class="px-3 py-2">Source</th>
              <th class="px-3 py-2">Prefixes Rx/Tx</th>
            </tr>
          </thead>
          <tbody class="divide-y divide-sr-line">
            <tr :if={@bgp_peers == []}>
              <td colspan="6" class="px-3 py-4 text-center text-sr-muted">
                No BGP peers for this device.
              </td>
            </tr>
            <tr :for={peer <- @bgp_peers}>
              <td class="px-3 py-2">{peer.vrf}</td>
              <td class="px-3 py-2 font-mono">{peer.peer_ip}</td>
              <td class="px-3 py-2 font-mono">AS{peer.remote_asn || "-"}</td>
              <td class="px-3 py-2">{peer.state}</td>
              <td class="px-3 py-2 uppercase">{peer.source}</td>
              <td class="px-3 py-2 font-mono">
                {peer.prefixes_received} / {peer.prefixes_advertised}
              </td>
            </tr>
          </tbody>
        </table>
      </section>

      <section class="rounded-sr-control border border-sr-line bg-sr-surface overflow-x-auto">
        <div class="border-b border-sr-line px-4 py-2.5 text-xs font-semibold uppercase tracking-wider text-sr-muted">
          IS-IS &amp; OSPF Adjacencies ({length(@igp_adjacencies)})
        </div>
        <table class="min-w-full divide-y divide-sr-line text-xs">
          <thead class="text-left uppercase text-sr-muted">
            <tr>
              <th class="px-3 py-2">Protocol</th>
              <th class="px-3 py-2">Level / Area</th>
              <th class="px-3 py-2">Interface</th>
              <th class="px-3 py-2">Neighbor</th>
              <th class="px-3 py-2">State</th>
            </tr>
          </thead>
          <tbody class="divide-y divide-sr-line">
            <tr :if={@igp_adjacencies == []}>
              <td colspan="5" class="px-3 py-4 text-center text-sr-muted">
                No IGP adjacencies for this device.
              </td>
            </tr>
            <tr :for={adj <- @igp_adjacencies}>
              <td class="px-3 py-2 uppercase">{adj.protocol}</td>
              <td class="px-3 py-2">{adj.level_or_area}</td>
              <td class="px-3 py-2 font-mono">{adj.interface_name}</td>
              <td class="px-3 py-2 font-mono">{adj.neighbor_ip || adj.neighbor_id}</td>
              <td class="px-3 py-2">{adj.state}</td>
            </tr>
          </tbody>
        </table>
      </section>

      <section class="rounded-sr-control border border-sr-line bg-sr-surface overflow-x-auto">
        <div class="border-b border-sr-line px-4 py-2.5 text-xs font-semibold uppercase tracking-wider text-sr-muted">
          BFD Sessions ({length(@bfd_sessions)})
        </div>
        <table class="min-w-full divide-y divide-sr-line text-xs">
          <thead class="text-left uppercase text-sr-muted">
            <tr>
              <th class="px-3 py-2">Remote IP</th>
              <th class="px-3 py-2">Interface</th>
              <th class="px-3 py-2">State</th>
              <th class="px-3 py-2">Flaps (1h / 24h)</th>
              <th class="px-3 py-2">Health</th>
            </tr>
          </thead>
          <tbody class="divide-y divide-sr-line">
            <tr :if={@bfd_sessions == []}>
              <td colspan="5" class="px-3 py-4 text-center text-sr-muted">
                No BFD sessions for this device.
              </td>
            </tr>
            <tr :for={s <- @bfd_sessions}>
              <td class="px-3 py-2 font-mono">{s.remote_ip}</td>
              <td class="px-3 py-2 font-mono">{s.interface_name}</td>
              <td class="px-3 py-2">{s.state}</td>
              <td class="px-3 py-2 font-mono">{s.flaps_1h} / {s.flaps_24h}</td>
              <td class="px-3 py-2">{if(s.is_flapping, do: "Flapping", else: "Stable")}</td>
            </tr>
          </tbody>
        </table>
      </section>

      <section class="rounded-sr-control border border-sr-line bg-sr-surface overflow-x-auto">
        <div class="border-b border-sr-line px-4 py-2.5 text-xs font-semibold uppercase tracking-wider text-sr-muted">
          L2VPN &amp; VRF Services ({length(@l2vpn_services)})
        </div>
        <table class="min-w-full divide-y divide-sr-line text-xs">
          <thead class="text-left uppercase text-sr-muted">
            <tr>
              <th class="px-3 py-2">Type</th>
              <th class="px-3 py-2">Service Name</th>
              <th class="px-3 py-2">State</th>
              <th class="px-3 py-2">PE Count</th>
              <th class="px-3 py-2">MAC FDB</th>
            </tr>
          </thead>
          <tbody class="divide-y divide-sr-line">
            <tr :if={@l2vpn_services == []}>
              <td colspan="5" class="px-3 py-4 text-center text-sr-muted">
                No L2VPN or VRF services for this device.
              </td>
            </tr>
            <tr :for={svc <- @l2vpn_services}>
              <td class="px-3 py-2 uppercase">{svc.service_type}</td>
              <td class="px-3 py-2 font-medium">{svc.service_name}</td>
              <td class="px-3 py-2">{svc.oper_state}</td>
              <td class="px-3 py-2 font-mono">{svc.pe_count}</td>
              <td class="px-3 py-2 font-mono">
                {svc.mac_fdb_count}{if(svc.mac_fdb_limit, do: " / #{svc.mac_fdb_limit}", else: "")}
              </td>
            </tr>
          </tbody>
        </table>
      </section>
    </div>
    """
  end
end
