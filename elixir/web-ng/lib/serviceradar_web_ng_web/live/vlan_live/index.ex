defmodule ServiceRadarWebNGWeb.VlanLive.Index do
  @moduledoc """
  Fleet VLAN Inventory matrix (`/vlans`).

  Flags cross-switch VLAN name variations (`name_variation: true`), displays
  tagged/untagged port membership, and summarizes unique learned MAC counts.
  """

  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadar.Identity.RBAC, as: CoreRBAC
  alias ServiceRadar.NetworkDiscovery.L2Inventory.Queries

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "VLAN Inventory")
     |> assign(:vlan_filter, "")
     |> assign(:vlans, [])
     |> assign(:authorized?, authorized?(socket.assigns[:current_scope]))}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    vlan_filter = params["vlan_id"] || ""

    socket =
      socket
      |> assign(:vlan_filter, vlan_filter)
      |> maybe_load_vlans(vlan_filter)

    {:noreply, socket}
  end

  @impl true
  def handle_event("filter_vlan", %{"vlan_id" => vlan_id}, socket) do
    {:noreply, push_patch(socket, to: ~p"/vlans?vlan_id=#{String.trim(vlan_id)}")}
  end

  defp maybe_load_vlans(socket, vlan_filter) do
    if connected?(socket) and socket.assigns.authorized? do
      filters =
        if String.trim(vlan_filter) == "",
          do: %{limit: 500},
          else: %{vlan_id: String.trim(vlan_filter), limit: 500}

      assign(socket, :vlans, Queries.list_vlan_matrix(filters))
    else
      socket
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
      <div id="vlan-inventory" class="space-y-6">
        <div class="flex flex-wrap items-center justify-between gap-4 border-b border-sr-line pb-4">
          <div>
            <h1 class="text-2xl font-semibold tracking-tight text-sr-ink">Fleet VLAN Inventory</h1>
            <p class="mt-1 text-sm text-sr-muted">
              Cross-switch VLAN matrix with name-variation alerts, tagged/untagged membership, and unique learned MAC counts.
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
                  <th class="px-4 py-3">Switches</th>
                  <th class="px-4 py-3">Unique MACs</th>
                </tr>
              </thead>
              <tbody class="divide-y divide-sr-line text-sr-ink">
                <tr :if={@vlans == []}>
                  <td colspan="5" class="px-4 py-8 text-center text-sr-muted">
                    No VLAN records persisted yet.
                  </td>
                </tr>
                <tr :for={vlan <- @vlans} class="hover:bg-sr-line/20 transition">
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
                  <td class="px-4 py-3 font-mono text-xs">{vlan.switch_count}</td>
                  <td class="px-4 py-3 font-mono text-xs">{vlan.unique_mac_count}</td>
                </tr>
              </tbody>
            </table>
          </div>
        <% end %>
      </div>
    </Layouts.app>
    """
  end
end
