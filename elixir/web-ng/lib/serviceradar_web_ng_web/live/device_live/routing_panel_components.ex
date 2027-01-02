defmodule ServiceRadarWebNGWeb.DeviceLive.RoutingPanelComponents do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  attr :bgp_peers, :any, default: []
  attr :igp_adjacencies, :any, default: []
  attr :bfd_sessions, :any, default: []
  attr :l2vpn_services, :any, default: []
  attr :pages, :map, default: %{}
  attr :has_next, :map, default: %{}
  attr :row_counts, :map, default: %{}
  attr :errors, :map, default: %{}

  def device_routing_panel(assigns) do
    ~H"""
    <div id="device-routing-panel" class="space-y-6">
      <section class="rounded-sr-control border border-sr-line bg-sr-surface overflow-x-auto">
        <div class="border-b border-sr-line px-4 py-2.5 text-xs font-semibold uppercase tracking-wider text-sr-muted">
          BGP Peers ({Map.get(@row_counts, "bgp", 0)})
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
          <tbody
            id="device-routing-bgp-rows"
            phx-update="stream"
            class="divide-y divide-sr-line"
          >
            <tr
              :if={is_binary(Map.get(@errors, "bgp"))}
              id="device-routing-bgp-error"
              role="alert"
            >
              <td colspan="6" class="px-3 py-4 text-center text-sr-danger">
                {Map.get(@errors, "bgp")}
              </td>
            </tr>
            <tr
              :if={!is_binary(Map.get(@errors, "bgp"))}
              id="device-routing-bgp-empty"
              class="hidden only:table-row"
            >
              <td colspan="6" class="px-3 py-4 text-center text-sr-muted">
                No BGP peers for this device.
              </td>
            </tr>
            <tr :for={{dom_id, peer} <- @bgp_peers} id={dom_id}>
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
        <div class="border-t border-sr-line px-4 py-2">
          <.device_table_pagination
            id="device-routing-bgp-pagination"
            event="paginate_routing"
            target_key="section"
            target_value="bgp"
            page={Map.get(@pages, "bgp", 1)}
            has_next={Map.get(@has_next, "bgp", false)}
            row_count={Map.get(@row_counts, "bgp", 0)}
          />
        </div>
      </section>

      <section class="rounded-sr-control border border-sr-line bg-sr-surface overflow-x-auto">
        <div class="border-b border-sr-line px-4 py-2.5 text-xs font-semibold uppercase tracking-wider text-sr-muted">
          IS-IS &amp; OSPF Adjacencies ({Map.get(@row_counts, "igp", 0)})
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
          <tbody
            id="device-routing-igp-rows"
            phx-update="stream"
            class="divide-y divide-sr-line"
          >
            <tr
              :if={is_binary(Map.get(@errors, "igp"))}
              id="device-routing-igp-error"
              role="alert"
            >
              <td colspan="5" class="px-3 py-4 text-center text-sr-danger">
                {Map.get(@errors, "igp")}
              </td>
            </tr>
            <tr
              :if={!is_binary(Map.get(@errors, "igp"))}
              id="device-routing-igp-empty"
              class="hidden only:table-row"
            >
              <td colspan="5" class="px-3 py-4 text-center text-sr-muted">
                No IGP adjacencies for this device.
              </td>
            </tr>
            <tr :for={{dom_id, adj} <- @igp_adjacencies} id={dom_id}>
              <td class="px-3 py-2 uppercase">{adj.protocol}</td>
              <td class="px-3 py-2">{adj.level_or_area}</td>
              <td class="px-3 py-2 font-mono">{adj.interface_name}</td>
              <td class="px-3 py-2 font-mono">{adj.neighbor_ip || adj.neighbor_id}</td>
              <td class="px-3 py-2">{adj.state}</td>
            </tr>
          </tbody>
        </table>
        <div class="border-t border-sr-line px-4 py-2">
          <.device_table_pagination
            id="device-routing-igp-pagination"
            event="paginate_routing"
            target_key="section"
            target_value="igp"
            page={Map.get(@pages, "igp", 1)}
            has_next={Map.get(@has_next, "igp", false)}
            row_count={Map.get(@row_counts, "igp", 0)}
          />
        </div>
      </section>

      <section class="rounded-sr-control border border-sr-line bg-sr-surface overflow-x-auto">
        <div class="border-b border-sr-line px-4 py-2.5 text-xs font-semibold uppercase tracking-wider text-sr-muted">
          BFD Sessions ({Map.get(@row_counts, "bfd", 0)})
        </div>
        <table class="min-w-full divide-y divide-sr-line text-xs">
          <thead class="text-left uppercase text-sr-muted">
            <tr>
              <th class="px-3 py-2">Local IP</th>
              <th class="px-3 py-2">Remote IP</th>
              <th class="px-3 py-2">Interface</th>
              <th class="px-3 py-2">State</th>
              <th class="px-3 py-2">Flaps (1h / 24h)</th>
              <th class="px-3 py-2">Health</th>
            </tr>
          </thead>
          <tbody
            id="device-routing-bfd-rows"
            phx-update="stream"
            class="divide-y divide-sr-line"
          >
            <tr
              :if={is_binary(Map.get(@errors, "bfd"))}
              id="device-routing-bfd-error"
              role="alert"
            >
              <td colspan="6" class="px-3 py-4 text-center text-sr-danger">
                {Map.get(@errors, "bfd")}
              </td>
            </tr>
            <tr
              :if={!is_binary(Map.get(@errors, "bfd"))}
              id="device-routing-bfd-empty"
              class="hidden only:table-row"
            >
              <td colspan="6" class="px-3 py-4 text-center text-sr-muted">
                No BFD sessions for this device.
              </td>
            </tr>
            <tr :for={{dom_id, s} <- @bfd_sessions} id={dom_id}>
              <td class="px-3 py-2 font-mono">{non_blank_or_dash(Map.get(s, :local_ip))}</td>
              <td class="px-3 py-2 font-mono">{s.remote_ip}</td>
              <td class="px-3 py-2 font-mono">{s.interface_name}</td>
              <td class="px-3 py-2">{s.state}</td>
              <td class="px-3 py-2 font-mono">{s.flaps_1h} / {s.flaps_24h}</td>
              <td class="px-3 py-2">{if(s.is_flapping, do: "Flapping", else: "Stable")}</td>
            </tr>
          </tbody>
        </table>
        <div class="border-t border-sr-line px-4 py-2">
          <.device_table_pagination
            id="device-routing-bfd-pagination"
            event="paginate_routing"
            target_key="section"
            target_value="bfd"
            page={Map.get(@pages, "bfd", 1)}
            has_next={Map.get(@has_next, "bfd", false)}
            row_count={Map.get(@row_counts, "bfd", 0)}
          />
        </div>
      </section>

      <section class="rounded-sr-control border border-sr-line bg-sr-surface overflow-x-auto">
        <div class="border-b border-sr-line px-4 py-2.5 text-xs font-semibold uppercase tracking-wider text-sr-muted">
          L2VPN &amp; VRF Services ({Map.get(@row_counts, "l2vpn", 0)})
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
          <tbody
            id="device-routing-l2vpn-rows"
            phx-update="stream"
            class="divide-y divide-sr-line"
          >
            <tr
              :if={is_binary(Map.get(@errors, "l2vpn"))}
              id="device-routing-l2vpn-error"
              role="alert"
            >
              <td colspan="5" class="px-3 py-4 text-center text-sr-danger">
                {Map.get(@errors, "l2vpn")}
              </td>
            </tr>
            <tr
              :if={!is_binary(Map.get(@errors, "l2vpn"))}
              id="device-routing-l2vpn-empty"
              class="hidden only:table-row"
            >
              <td colspan="5" class="px-3 py-4 text-center text-sr-muted">
                No L2VPN or VRF services for this device.
              </td>
            </tr>
            <tr :for={{dom_id, svc} <- @l2vpn_services} id={dom_id}>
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
        <div class="border-t border-sr-line px-4 py-2">
          <.device_table_pagination
            id="device-routing-l2vpn-pagination"
            event="paginate_routing"
            target_key="section"
            target_value="l2vpn"
            page={Map.get(@pages, "l2vpn", 1)}
            has_next={Map.get(@has_next, "l2vpn", false)}
            row_count={Map.get(@row_counts, "l2vpn", 0)}
          />
        </div>
      </section>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :event, :string, required: true
  attr :target_key, :string, required: true
  attr :target_value, :string, required: true
  attr :page, :integer, required: true
  attr :has_next, :boolean, required: true
  attr :row_count, :integer, required: true

  def device_table_pagination(assigns) do
    ~H"""
    <div id={@id} class="flex items-center justify-between text-xs text-sr-muted">
      <span>Page {@page} · Showing {@row_count} row(s)</span>
      <div class="flex items-center gap-2">
        <button
          :if={@page > 1}
          id={"#{@id}-prev"}
          type="button"
          phx-click={@event}
          phx-value-page={@page - 1}
          {%{"phx-value-#{@target_key}" => @target_value}}
          class="rounded-sr-control border border-sr-line bg-sr-surface px-2.5 py-1 text-sr-ink hover:bg-sr-line/30"
        >
          Previous
        </button>
        <button
          :if={@has_next}
          id={"#{@id}-next"}
          type="button"
          phx-click={@event}
          phx-value-page={@page + 1}
          {%{"phx-value-#{@target_key}" => @target_value}}
          class="rounded-sr-control border border-sr-line bg-sr-surface px-2.5 py-1 text-sr-ink hover:bg-sr-line/30"
        >
          Next
        </button>
      </div>
    </div>
    """
  end

  defp non_blank_or_dash(val) when is_binary(val) and val != "", do: val
  defp non_blank_or_dash(_), do: "-"
end
