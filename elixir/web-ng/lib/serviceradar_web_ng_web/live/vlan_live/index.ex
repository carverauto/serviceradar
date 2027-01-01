defmodule ServiceRadarWebNGWeb.VlanLive.Index do
  @moduledoc """
  Fleet VLAN Inventory matrix (`/vlans`).

  Flags cross-switch VLAN name variations (`name_variation: true`), displays
  per-switch tagged/untagged port membership, and summarizes distinct fleet-wide
  learned MAC counts with pagination and LiveView streams.
  """

  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadar.NetworkDiscovery.L2Inventory.Queries
  alias ServiceRadarWebNG.RBAC

  @page_size 100

  @impl true
  def mount(_params, _session, socket) do
    authorized? = RBAC.can?(socket.assigns[:current_scope], "devices.view")

    {:ok,
     socket
     |> assign(:page_title, "VLAN Inventory")
     |> assign(:vlan_filter, "")
     |> assign(:page, 1)
     |> assign(:has_next_page, false)
     |> assign(:row_count, 0)
     |> assign(:authorized?, authorized?)
     |> stream_configure(:vlans, dom_id: &"vlan-row-#{&1.vlan_id}")
     |> stream(:vlans, [])}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    vlan_filter = params["vlan_id"] || ""
    page = parse_page(params["page"])

    socket =
      socket
      |> assign(:vlan_filter, vlan_filter)
      |> assign(:page, page)
      |> maybe_load_vlans(vlan_filter, page)

    {:noreply, socket}
  end

  @impl true
  def handle_event("filter_vlan", %{"vlan_id" => vlan_id}, socket) do
    {:noreply, push_patch(socket, to: ~p"/vlans?vlan_id=#{String.trim(vlan_id)}&page=1")}
  end

  def handle_event("paginate", %{"page" => raw_page}, socket) do
    page = parse_page(raw_page)
    {:noreply, push_patch(socket, to: ~p"/vlans?vlan_id=#{socket.assigns.vlan_filter}&page=#{page}")}
  end

  defp maybe_load_vlans(socket, vlan_filter, page) do
    if connected?(socket) and socket.assigns.authorized? do
      offset = (page - 1) * @page_size
      base = %{limit: @page_size + 1, offset: offset}

      filters =
        if String.trim(vlan_filter) == "",
          do: base,
          else: Map.put(base, :vlan_id, String.trim(vlan_filter))

      rows = Queries.list_vlan_matrix(filters)
      {page_rows, has_next?} = split_page(rows)

      socket
      |> assign(:row_count, length(page_rows))
      |> assign(:has_next_page, has_next?)
      |> stream(:vlans, page_rows, reset: true)
    else
      socket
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

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div id="vlan-inventory" class="space-y-6">
        <div class="flex flex-wrap items-center justify-between gap-4 border-b border-sr-line pb-4">
          <div>
            <h1 class="text-2xl font-semibold tracking-tight text-sr-ink">Fleet VLAN Inventory</h1>
            <p class="mt-1 text-sm text-sr-muted">
              Cross-switch VLAN matrix with name-variation alerts, tagged/untagged membership, and distinct learned MAC counts.
            </p>
          </div>
          <form id="vlan-filter-form" phx-submit="filter_vlan" class="flex items-center gap-2">
            <input
              type="text"
              name="vlan_id"
              value={@vlan_filter}
              placeholder="Filter VLAN ID..."
              class="rounded-sr-control border border-sr-line bg-sr-surface px-3 py-1.5 text-sm text-sr-ink"
            />
            <button
              type="submit"
              class="rounded-sr-control bg-sr-brand px-3 py-1.5 text-sm font-medium text-white shadow-sr-button"
            >
              Filter
            </button>
          </form>
        </div>

        <%= if not @authorized? do %>
          <div
            id="vlan-unauthorized"
            class="rounded-sr-control border border-sr-line bg-sr-surface p-6 text-sm text-sr-muted"
          >
            Permission <code>devices.view</code> is required to view VLAN inventory.
          </div>
        <% else %>
          <div
            id="vlan-matrix-panel"
            class="overflow-x-auto rounded-sr-control border border-sr-line bg-sr-surface"
          >
            <table class="min-w-full divide-y divide-sr-line text-sm">
              <thead class="bg-sr-surface/70 text-left text-xs uppercase tracking-wider text-sr-muted">
                <tr>
                  <th class="px-4 py-3">VLAN ID</th>
                  <th class="px-4 py-3">Name(s)</th>
                  <th class="px-4 py-3">Consistency</th>
                  <th class="px-4 py-3">Switches &amp; Port Membership</th>
                  <th class="px-4 py-3">Unique MACs</th>
                </tr>
              </thead>
              <tbody
                id="vlan-matrix-rows"
                phx-update="stream"
                class="divide-y divide-sr-line text-sr-ink"
              >
                <tr id="vlan-matrix-empty" class="hidden only:table-row">
                  <td colspan="5" class="px-4 py-8 text-center text-sr-muted">
                    No VLAN records persisted yet.
                  </td>
                </tr>
                <tr
                  :for={{dom_id, vlan} <- @streams.vlans}
                  id={dom_id}
                  class="hover:bg-sr-line/20 transition align-top"
                >
                  <td class="px-4 py-3 font-mono font-semibold">{vlan.vlan_id}</td>
                  <td class="px-4 py-3">{Enum.join(vlan.names, ", ")}</td>
                  <td class="px-4 py-3">
                    <span
                      :if={vlan.name_variation}
                      class="inline-flex items-center rounded-full border border-amber-500/40 bg-amber-500/15 px-2 py-0.5 text-xs font-medium text-amber-700"
                    >
                      Name Variation
                    </span>
                    <span
                      :if={!vlan.name_variation}
                      class="inline-flex items-center rounded-full border border-emerald-500/30 bg-emerald-500/15 px-2 py-0.5 text-xs font-medium text-emerald-700"
                    >
                      Consistent
                    </span>
                  </td>
                  <td class="px-4 py-3 space-y-1.5">
                    <div class="text-xs text-sr-muted">{vlan.switch_count} switch(es)</div>
                    <div
                      :for={sw <- vlan.switches || []}
                      class="rounded border border-sr-line/70 bg-sr-surface/60 px-2.5 py-1.5 text-xs space-y-0.5"
                    >
                      <div class="flex items-center justify-between gap-2">
                        <.link
                          navigate={~p"/devices/#{sw.device_uid}"}
                          class="font-mono font-medium text-sr-brand hover:underline"
                        >
                          {sw.device_uid}
                        </.link>
                        <span class="text-sr-muted">{sw.name}</span>
                      </div>
                      <div class="font-mono text-[11px] text-sr-muted">
                        Tagged: {if((sw.tagged_ports || []) == [],
                          do: "-",
                          else: Enum.join(sw.tagged_ports, ", ")
                        )}
                      </div>
                      <div class="font-mono text-[11px] text-sr-muted">
                        Untagged: {if((sw.untagged_ports || []) == [],
                          do: "-",
                          else: Enum.join(sw.untagged_ports, ", ")
                        )}
                      </div>
                    </div>
                  </td>
                  <td class="px-4 py-3 font-mono text-xs">{vlan.unique_mac_count}</td>
                </tr>
              </tbody>
            </table>
          </div>

          <div id="vlan-pagination" class="flex items-center justify-between text-xs text-sr-muted">
            <span>Page {@page} · Showing {@row_count} VLAN(s)</span>
            <div class="flex items-center gap-2">
              <button
                :if={@page > 1}
                id="vlan-prev-page"
                type="button"
                phx-click="paginate"
                phx-value-page={@page - 1}
                class="rounded-sr-control border border-sr-line bg-sr-surface px-3 py-1 text-sr-ink hover:bg-sr-line/30"
              >
                Previous
              </button>
              <button
                :if={@has_next_page}
                id="vlan-next-page"
                type="button"
                phx-click="paginate"
                phx-value-page={@page + 1}
                class="rounded-sr-control border border-sr-line bg-sr-surface px-3 py-1 text-sr-ink hover:bg-sr-line/30"
              >
                Next
              </button>
            </div>
          </div>
        <% end %>
      </div>
    </Layouts.app>
    """
  end
end
