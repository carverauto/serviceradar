defmodule ServiceRadarWebNGWeb.SubnetExplorerLive.Index do
  @moduledoc """
  Interactive Subnet Explorer LiveView (`/subnets`).

  Provides observed IPv4/IPv6 CIDR tracks, ARP-only host discovery, IP/MAC
  switchport tracing, and a live binary CIDR calculator.
  """

  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadar.Identity.RBAC, as: CoreRBAC
  alias ServiceRadar.IPAM.SubnetExplorer

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Subnet Explorer")
     |> assign(:cidr_input, "192.0.2.0/24")
     |> assign(:cidr_result, calculate_default("192.0.2.0/24"))
     |> assign(:trace_input, "")
     |> assign(:trace_result, nil)
     |> assign(:tracks, [])
     |> assign(:authorized?, authorized?(socket.assigns[:current_scope]))}
  end

  @impl true
  def handle_params(_params, _uri, socket) do
    socket =
      if connected?(socket) and socket.assigns.authorized? do
        case SubnetExplorer.explore(%{}) do
          {:ok, tracks} -> assign(socket, :tracks, tracks)
          _ -> socket
        end
      else
        socket
      end

    {:noreply, socket}
  end

  @impl true
  def handle_event("calculate_cidr", %{"cidr" => raw_cidr}, socket) do
    result =
      case SubnetExplorer.calculate_cidr(raw_cidr) do
        {:ok, info} -> {:ok, info}
        {:error, :invalid_cidr} -> {:error, "Enter a valid IPv4 or IPv6 CIDR (e.g. 192.0.2.0/24)."}
      end

    {:noreply,
     socket
     |> assign(:cidr_input, raw_cidr)
     |> assign(:cidr_result, result)}
  end

  @impl true
  def handle_event("trace_endpoint", %{"query" => raw_query}, socket) do
    trimmed = String.trim(raw_query)

    result =
      if trimmed == "" or not socket.assigns.authorized? do
        nil
      else
        case SubnetExplorer.trace_endpoint(trimmed) do
          {:ok, data} -> data
          _ -> nil
        end
      end

    {:noreply,
     socket
     |> assign(:trace_input, raw_query)
     |> assign(:trace_result, result)}
  end

  defp calculate_default(cidr) do
    case SubnetExplorer.calculate_cidr(cidr) do
      {:ok, info} -> {:ok, info}
      _ -> nil
    end
  end

  defp authorized?(%{permissions: %MapSet{} = perms}) do
    CoreRBAC.Catalog.holds?(perms, "devices.view")
  end

  defp authorized?(%{user: user}) when not is_nil(user) do
    CoreRBAC.Catalog.holds?(CoreRBAC.permissions_for_user(user), "devices.view")
  end

  defp authorized?(_), do: false

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div id="subnet-explorer" class="space-y-6">
        <div class="border-b border-sr-line pb-4">
          <h1 class="text-2xl font-semibold tracking-tight text-sr-ink">Subnet Explorer</h1>
          <p class="mt-1 text-sm text-sr-muted">
            Observed IPv4/IPv6 CIDR utilization tracks, ARP-only host correlation, switchport tracing, and binary CIDR calculator.
          </p>
        </div>

        <div class="grid gap-6 lg:grid-cols-2">
          <section
            id="cidr-calculator"
            class="rounded-sr-control border border-sr-line bg-sr-surface p-5 space-y-4"
          >
            <h2 class="text-base font-semibold text-sr-ink">Binary CIDR Calculator</h2>
            <form id="cidr-calc-form" phx-submit="calculate_cidr" class="flex items-center gap-2">
              <input
                type="text"
                name="cidr"
                value={@cidr_input}
                placeholder="192.0.2.0/24"
                class="flex-1 rounded-sr-control border border-sr-line bg-transparent px-3 py-1.5 font-mono text-sm text-sr-ink"
              />
              <button
                type="submit"
                class="rounded-sr-control bg-sr-brand px-3 py-1.5 text-sm font-medium text-white shadow-sr-button"
              >
                Calculate
              </button>
            </form>
            <%= case @cidr_result do %>
              <% {:ok, info} -> %>
                <dl class="grid grid-cols-2 gap-3 text-xs">
                  <div>
                    <dt class="text-sr-muted">Normalized</dt><dd class="font-mono text-sr-ink">
                      {info.cidr}
                    </dd>
                  </div>
                  <div>
                    <dt class="text-sr-muted">Usable Hosts</dt><dd class="font-mono text-sr-ink">
                      {info.usable_hosts}
                    </dd>
                  </div>
                  <div>
                    <dt class="text-sr-muted">Range</dt><dd class="font-mono text-sr-ink">
                      {info.first_host} – {info.last_host}
                    </dd>
                  </div>
                  <div>
                    <dt class="text-sr-muted">Netmask</dt><dd class="font-mono text-sr-ink">
                      {info.netmask || "N/A"}
                    </dd>
                  </div>
                  <div class="col-span-2">
                    <dt class="text-sr-muted">Binary Network Bits</dt>
                    <dd class="mt-1 break-all rounded-sr-control bg-sr-line/30 p-2 font-mono text-[11px] text-sr-ink">
                      {info.network_bits}
                    </dd>
                  </div>
                </dl>
              <% {:error, msg} -> %>
                <p class="text-xs text-rose-600">{msg}</p>
              <% _ -> %>
            <% end %>
          </section>

          <section
            id="endpoint-tracer"
            class="rounded-sr-control border border-sr-line bg-sr-surface p-5 space-y-4"
          >
            <h2 class="text-base font-semibold text-sr-ink">IP / MAC Switchport Trace</h2>
            <form id="trace-endpoint-form" phx-submit="trace_endpoint" class="flex items-center gap-2">
              <input
                type="text"
                name="query"
                value={@trace_input}
                placeholder="192.0.2.10 or 02:00:5e:cd:20:f3"
                class="flex-1 rounded-sr-control border border-sr-line bg-transparent px-3 py-1.5 font-mono text-sm text-sr-ink"
              />
              <button
                type="submit"
                class="rounded-sr-control bg-sr-brand px-3 py-1.5 text-sm font-medium text-white shadow-sr-button"
              >
                Trace
              </button>
            </form>
            <div :if={@trace_result} class="space-y-2 text-xs">
              <p class="text-sr-muted">
                Matched {length(@trace_result.arp_entries)} ARP/NDP row(s) and {length(
                  @trace_result.switchports
                )} FDB switchport(s).
              </p>
              <div
                :for={port <- @trace_result.switchports}
                class="rounded-sr-control border border-sr-line/70 px-3 py-2 font-mono"
              >
                {port["device_uid"]} · {port["if_name"]} · VLAN {port["vlan_id"]} ({port[
                  "mac_address"
                ]})
              </div>
            </div>
          </section>
        </div>

        <section
          id="observed-subnets-panel"
          class="overflow-x-auto rounded-sr-control border border-sr-line bg-sr-surface"
        >
          <table class="min-w-full divide-y divide-sr-line text-sm">
            <thead class="bg-sr-surface/70 text-left text-xs uppercase tracking-wider text-sr-muted">
              <tr>
                <th class="px-4 py-3">CIDR</th>
                <th class="px-4 py-3">Interfaces</th>
                <th class="px-4 py-3">ARP Hosts</th>
                <th class="px-4 py-3">ARP-Only</th>
                <th class="px-4 py-3">Utilization</th>
              </tr>
            </thead>
            <tbody class="divide-y divide-sr-line text-sr-ink">
              <tr :if={@tracks == []}>
                <td colspan="5" class="px-4 py-8 text-center text-sr-muted">
                  No observed subnets found yet.
                </td>
              </tr>
              <tr :for={track <- @tracks} class="hover:bg-sr-line/20 transition">
                <td class="px-4 py-3 font-mono font-medium">{track.cidr}</td>
                <td class="px-4 py-3 font-mono text-xs">{track.interface_count}</td>
                <td class="px-4 py-3 font-mono text-xs">{track.arp_count}</td>
                <td class="px-4 py-3 font-mono text-xs">{track.arp_only_count}</td>
                <td class="px-4 py-3">
                  <div class="flex items-center gap-2">
                    <div class="h-2 w-28 overflow-hidden rounded-full bg-sr-line/40">
                      <div class="h-full bg-sr-brand" style={"width: #{track.utilization_pct}%"} />
                    </div>
                    <span class="font-mono text-xs">{track.utilization_pct}%</span>
                  </div>
                </td>
              </tr>
            </tbody>
          </table>
        </section>
      </div>
    </Layouts.app>
    """
  end
end
