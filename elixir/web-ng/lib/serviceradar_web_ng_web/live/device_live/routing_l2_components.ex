defmodule ServiceRadarWebNGWeb.DeviceLive.RoutingL2Components do
  @moduledoc """
  Reusable per-device UI components for:
  - Inline LAG / Port-Channel member badges on Device Ports rows
  - Device Routing tab (BGP, IS-IS/OSPF, BFD, L2VPN)
  - Device L2 Switching sub-tabs (VLANs, STP, ARP/NDP, FDB, Neighbours)
  """

  use ServiceRadarWebNGWeb, :html

  attr :members, :list, default: []

  @doc "Renders inline linked member badges for a LAG / Port-Channel row."
  def lag_member_badges(assigns) do
    ~H"""
    <div :if={@members != []} class="mt-1 flex flex-wrap gap-1">
      <span
        :for={member <- @members}
        class="inline-flex items-center rounded-full border border-sr-line bg-sr-line/30 px-2 py-0.5 font-mono text-[11px] text-sr-ink"
      >
        {member.member_if_name}
      </span>
    </div>
    """
  end

  attr :subtab, :string, default: "vlans"
  attr :vlans, :list, default: []
  attr :stp_ports, :list, default: []
  attr :arp_entries, :list, default: []
  attr :fdb_entries, :list, default: []

  @doc "Renders per-device L2 switching sub-tabs (`VLANs`, `STP`, `ARP/NDP`, `FDB`)."
  def l2_switching_panel(assigns) do
    ~H"""
    <div id="device-l2-panel" class="space-y-4">
      <div class="flex items-center gap-2 border-b border-sr-line pb-2 text-xs font-medium">
        <span
          :for={
            {id, label} <- [{"vlans", "VLANs"}, {"stp", "STP"}, {"arp", "ARP/NDP"}, {"fdb", "FDB"}]
          }
          class={[
            "rounded-sr-control px-2.5 py-1",
            @subtab == id && "bg-sr-brand text-white",
            @subtab != id && "text-sr-muted"
          ]}
        >
          {label}
        </span>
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
                </tr>
              </thead>
              <tbody class="divide-y divide-sr-line">
                <tr :for={p <- @stp_ports}>
                  <td class="px-3 py-2 font-mono">{p.if_name}</td>
                  <td class="px-3 py-2">{p.port_role}</td>
                  <td class="px-3 py-2">{p.port_state}</td>
                  <td class="px-3 py-2 font-mono">{p.path_cost || "-"}</td>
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
                </tr>
              </thead>
              <tbody class="divide-y divide-sr-line">
                <tr :for={a <- @arp_entries}>
                  <td class="px-3 py-2 font-mono">{a.ip_address}</td>
                  <td class="px-3 py-2 font-mono">{a.mac_address}</td>
                  <td class="px-3 py-2 font-mono">{a.if_name || "-"}</td>
                  <td class="px-3 py-2 font-mono">{a.vlan_id || "-"}</td>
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
                <tr :for={f <- @fdb_entries}>
                  <td class="px-3 py-2 font-mono">{f.mac_address}</td>
                  <td class="px-3 py-2 font-mono">{f.vlan_id}</td>
                  <td class="px-3 py-2 font-mono">{f.if_name}</td>
                  <td class="px-3 py-2">{f.entry_status}</td>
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
                  <th class="px-3 py-2">Tagged</th>
                  <th class="px-3 py-2">Untagged</th>
                </tr>
              </thead>
              <tbody class="divide-y divide-sr-line">
                <tr :for={v <- @vlans}>
                  <td class="px-3 py-2 font-mono">{v.vlan_id}</td>
                  <td class="px-3 py-2">{v.name}</td>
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
end
