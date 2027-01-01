defmodule ServiceRadarWebNGWeb.SubnetExplorerLive.Index do
  @moduledoc """
  Interactive Subnet Explorer LiveView (`/subnets`).

  Provides observed IPv4/IPv6 CIDR tracks (with allocated interfaces, ARP-only
  hosts, and routing evidence), IP/MAC switchport tracing, and a live binary
  CIDR calculator.
  """

  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadar.IPAM.SubnetExplorer
  alias ServiceRadarWebNG.RBAC

  require Logger

  @page_size 100

  @impl true
  def mount(_params, _session, socket) do
    authorized? = RBAC.can?(socket.assigns[:current_scope], "devices.view")
    can_view_routing? = RBAC.can?(socket.assigns[:current_scope], "observability.events.view")

    {:ok,
     socket
     |> assign(:page_title, "Subnet Explorer")
     |> assign(:cidr_input, "192.0.2.0/24")
     |> assign(:cidr_result, calculate_default("192.0.2.0/24"))
     |> assign(:trace_input, "")
     |> assign(:trace_result, nil)
     |> assign(:trace_error, nil)
     |> assign(:explore_error, nil)
     |> assign(:filter_q, nil)
     |> assign(:filter_cidr, nil)
     |> assign(:page, 1)
     |> assign(:has_next_page, false)
     |> assign(:track_count, 0)
     |> assign(:authorized?, authorized?)
     |> assign(:can_view_routing?, can_view_routing?)
     |> stream_configure(:tracks, dom_id: &"subnet-track-#{String.replace(&1.cidr, ["/", ":", "."], "-")}")
     |> stream(:tracks, [])}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    page = parse_page(params["page"])
    offset = (page - 1) * @page_size
    filter_q = blank_to_nil(params["q"])
    filter_cidr = blank_to_nil(params["cidr"])

    socket =
      socket
      |> assign(:filter_q, filter_q)
      |> assign(:filter_cidr, filter_cidr)

    socket =
      if connected?(socket) and socket.assigns.authorized? do
        query_params =
          %{limit: @page_size + 1, offset: offset}
          |> maybe_put(:cidr, filter_cidr)
          |> maybe_put(:q, filter_q)

        case SubnetExplorer.explore(query_params,
               include_routing_details: socket.assigns.can_view_routing?
             ) do
          {:ok, tracks} ->
            {page_tracks, has_next?} = split_page(tracks)

            socket
            |> assign(:page, page)
            |> assign(:has_next_page, has_next?)
            |> assign(:track_count, length(page_tracks))
            |> assign(:explore_error, nil)
            |> stream(:tracks, page_tracks, reset: true)

          {:error, :invalid_cidr} ->
            socket
            |> assign(:page, page)
            |> assign(:has_next_page, false)
            |> assign(:track_count, 0)
            |> assign(:explore_error, "Invalid CIDR filter supplied.")
            |> stream(:tracks, [], reset: true)

          {:error, reason} ->
            Logger.error("SubnetExplorerLive explore failed", reason: inspect(reason))

            socket
            |> assign(:page, page)
            |> assign(:has_next_page, false)
            |> assign(:track_count, 0)
            |> assign(:explore_error, "Unable to load observed subnets right now.")
            |> stream(:tracks, [], reset: true)
        end
      else
        assign(socket, :page, page)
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

    {result, trace_error} =
      cond do
        trimmed == "" ->
          {nil, nil}

        not socket.assigns.authorized? ->
          {nil, "Permission devices.view is required to trace endpoints."}

        true ->
          case SubnetExplorer.trace_endpoint(trimmed) do
            {:ok, data} ->
              {data, nil}

            {:error, reason} ->
              Logger.error("SubnetExplorerLive trace failed", reason: inspect(reason))
              {nil, "Unable to trace endpoint right now."}
          end
      end

    {:noreply,
     socket
     |> assign(:trace_input, raw_query)
     |> assign(:trace_result, result)
     |> assign(:trace_error, trace_error)}
  end

  def handle_event("paginate", %{"page" => raw_page}, socket) do
    query_params =
      [{"page", Integer.to_string(parse_page(raw_page))}]
      |> maybe_append_query("q", socket.assigns.filter_q)
      |> maybe_append_query("cidr", socket.assigns.filter_cidr)

    {:noreply, push_patch(socket, to: "/subnets?" <> URI.encode_query(query_params))}
  end

  defp blank_to_nil(val) when is_binary(val) do
    case String.trim(val) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(_), do: nil

  defp maybe_append_query(params, _key, nil), do: params
  defp maybe_append_query(params, key, val), do: params ++ [{key, val}]

  defp calculate_default(cidr) do
    case SubnetExplorer.calculate_cidr(cidr) do
      {:ok, info} -> {:ok, info}
      _ -> nil
    end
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

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, ""), do: map
  defp maybe_put(map, key, val), do: Map.put(map, key, val)

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div id="subnet-explorer" class="space-y-6">
        <div class="border-b border-sr-line pb-4">
          <h1 class="text-2xl font-semibold tracking-tight text-sr-ink">Subnet Explorer</h1>
          <p class="mt-1 text-sm text-sr-muted">
            Observed IPv4/IPv6 CIDR utilization tracks, allocated interfaces, ARP-only host correlation, routing evidence, and binary CIDR calculator.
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
            <div
              :if={@trace_error}
              id="trace-endpoint-error"
              class="rounded-sr-control border border-rose-500/40 bg-rose-500/10 px-3 py-2 text-xs text-rose-700"
            >
              {@trace_error}
            </div>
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

        <div
          :if={@explore_error}
          id="subnet-explore-error"
          class="rounded-sr-control border border-rose-500/40 bg-rose-500/10 p-4 text-sm text-rose-700"
        >
          {@explore_error}
        </div>

        <section
          id="observed-subnets-panel"
          class="overflow-x-auto rounded-sr-control border border-sr-line bg-sr-surface"
        >
          <table class="min-w-full divide-y divide-sr-line text-sm">
            <thead class="bg-sr-surface/70 text-left text-xs uppercase tracking-wider text-sr-muted">
              <tr>
                <th class="px-4 py-3">CIDR &amp; Boundaries</th>
                <th class="px-4 py-3">Allocated Interfaces</th>
                <th class="px-4 py-3">ARP-Only Hosts</th>
                <th class="px-4 py-3">Routing Breakdown</th>
                <th class="px-4 py-3">Utilization</th>
              </tr>
            </thead>
            <tbody
              id="observed-subnets-rows"
              phx-update="stream"
              class="divide-y divide-sr-line text-sr-ink"
            >
              <tr id="observed-subnets-empty" class="hidden only:table-row">
                <td colspan="5" class="px-4 py-8 text-center text-sr-muted">
                  No observed subnets found yet.
                </td>
              </tr>
              <tr
                :for={{dom_id, track} <- @streams.tracks}
                id={dom_id}
                class="hover:bg-sr-line/20 transition align-top"
              >
                <td class="px-4 py-3">
                  <div class="font-mono font-medium">{track.cidr}</div>
                  <div class="font-mono text-[11px] text-sr-muted">
                    {track.first_host} – {track.last_host}
                  </div>
                </td>
                <td class="px-4 py-3 space-y-1 text-xs">
                  <div class="font-mono text-sr-muted">{track.interface_count} interface(s)</div>
                  <div
                    :for={iface <- Enum.take(track.interfaces || [], 5)}
                    class="font-mono text-[11px]"
                  >
                    {iface["ip_address"] || iface[:ip_address]} · {iface["device_uid"] ||
                      iface[:device_uid]} ({iface["if_name"] || iface[:if_name]})
                  </div>
                </td>
                <td class="px-4 py-3 space-y-1 text-xs">
                  <div class="font-mono text-sr-muted">
                    {track.arp_only_count} ARP-only ({track.arp_count} total ARP)
                  </div>
                  <div
                    :for={host <- Enum.take(track.arp_only_hosts || [], 5)}
                    class="font-mono text-[11px]"
                  >
                    {host.ip_address} · {host.mac_address}
                  </div>
                </td>
                <td class="px-4 py-3 space-y-1 text-xs">
                  <div class="font-mono text-sr-muted">
                    {Map.get(track, :routing_count, 0)} peer(s)
                  </div>
                  <div
                    :for={
                      peer <-
                        if(@can_view_routing?,
                          do: Enum.take(Map.get(track, :routing_entries, []), 5),
                          else: []
                        )
                    }
                    class="font-mono text-[11px]"
                  >
                    {String.upcase(to_string(peer["protocol"] || peer[:protocol] || "routing"))} {peer[
                      "peer_ip"
                    ] || peer[:peer_ip]} ({peer["state"] || peer[:state]})
                  </div>
                </td>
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

        <div id="subnet-pagination" class="flex items-center justify-between text-xs text-sr-muted">
          <span>Page {@page} · Showing {@track_count} subnet(s)</span>
          <div class="flex items-center gap-2">
            <button
              :if={@page > 1}
              id="subnet-prev-page"
              type="button"
              phx-click="paginate"
              phx-value-page={@page - 1}
              class="rounded-sr-control border border-sr-line bg-sr-surface px-3 py-1 text-sr-ink hover:bg-sr-line/30"
            >
              Previous
            </button>
            <button
              :if={@has_next_page}
              id="subnet-next-page"
              type="button"
              phx-click="paginate"
              phx-value-page={@page + 1}
              class="rounded-sr-control border border-sr-line bg-sr-surface px-3 py-1 text-sr-ink hover:bg-sr-line/30"
            >
              Next
            </button>
          </div>
        </div>
      </div>
    </Layouts.app>
    """
  end
end
