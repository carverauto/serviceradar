defmodule ServiceRadarWebNGWeb.PowerLive.Index do
  @moduledoc """
  Datacenter Power Topology & kWh/kW Power Billing LiveView.

  Delegates topology reads, 3-phase UPS/PDU telemetry overviews, and power
  billing calculations to `ServiceRadar.Accounting.PowerService`.
  """

  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadar.Accounting.PowerService
  alias ServiceRadar.Identity.RBAC, as: CoreRBAC

  @impl true
  def mount(_params, _session, socket) do
    scope = socket.assigns[:current_scope]
    can_view? = has_permission?(scope, "accounting.view")

    socket =
      socket
      |> assign(:page_title, "Datacenter Power")
      |> assign(:current_path, "/power")
      |> assign(:srql, %{enabled: false, page_path: "/power"})
      |> assign(:can_view?, can_view?)
      |> assign(:edges, [])
      |> assign(:accounts, [])
      |> assign(:selected_device_uid, nil)
      |> assign(:device_power, nil)

    socket =
      if connected?(socket) and can_view? do
        load_data(socket)
      else
        socket
      end

    {:ok, socket}
  end

  @impl true
  def handle_event("inspect_device", %{"uid" => uid}, socket) do
    if socket.assigns.can_view? do
      {:ok, overview} = PowerService.device_power_overview(uid)
      {:noreply, socket |> assign(:selected_device_uid, uid) |> assign(:device_power, overview)}
    else
      {:noreply, put_flash(socket, :error, "Not authorized to inspect power telemetry.")}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} srql={@srql}>
      <div class="mx-auto max-w-7xl space-y-6 p-6">
        <div class="flex flex-wrap items-center justify-between gap-4 border-b border-sr-line pb-4">
          <div>
            <h1 class="text-2xl font-semibold text-sr-ink">
              Datacenter Power &amp; 3-Phase UPS/PDU Accounting
            </h1>
            <p class="mt-1 text-sm text-sr-muted">
              Utility meter &rarr; UPS &rarr; ATS &rarr; busway &rarr; RPP &rarr; PDU &rarr; rack outlet topology and kWh/kW billing.
            </p>
          </div>
          <.link
            navigate={~p"/accounting"}
            class="inline-flex items-center gap-2 rounded-sr-control border border-sr-line bg-sr-surface px-3 py-1.5 text-sm font-medium text-sr-ink hover:bg-sr-surface-alt"
          >
            <.icon name="hero-chart-bar" class="h-4 w-4 text-sr-brand" /> Traffic Accounting
          </.link>
        </div>

        <%= if not @can_view? do %>
          <div
            id="power-unauthorized"
            class="rounded-lg border border-sr-line bg-sr-surface p-6 text-sm text-sr-muted"
          >
            You do not have <code class="font-mono">accounting.view</code> permission.
          </div>
        <% else %>
          <div class="grid grid-cols-1 gap-6 lg:grid-cols-2">
            <section
              id="power-topology-panel"
              class="rounded-lg border border-sr-line bg-sr-surface p-4"
            >
              <h2 class="text-sm font-semibold uppercase tracking-wide text-sr-muted">
                Power Distribution Topology
              </h2>
              <%= if @edges == [] do %>
                <p class="mt-3 text-sm text-sr-muted">
                  No power topology edges configured. Add edges via <code class="font-mono">POST /api/v1/power/topology/edges</code>.
                </p>
              <% else %>
                <ul class="mt-3 space-y-2">
                  <%= for edge <- @edges do %>
                    <li class="flex flex-wrap items-center justify-between gap-2 rounded-md border border-sr-line px-3 py-2 text-xs">
                      <span class="font-mono text-sr-ink">
                        <span class="text-sr-muted">[{edge.source_kind}]</span> {edge.source_label ||
                          edge.source_uid} &rarr;
                        <span class="text-sr-muted">[{edge.target_kind}]</span> {edge.target_label ||
                          edge.target_uid}
                      </span>
                      <div class="flex items-center gap-2">
                        <%= if edge.phase do %>
                          <span class="rounded border border-sr-line px-1.5 py-0.5 text-sr-muted">Phase {edge.phase}</span>
                        <% end %>
                        <%= if edge.rated_kw do %>
                          <span class="text-sr-muted">{Decimal.to_string(edge.rated_kw)} kW</span>
                        <% end %>
                        <button
                          type="button"
                          phx-click="inspect_device"
                          phx-value-uid={edge.target_uid}
                          class="rounded border border-sr-line px-2 py-0.5 text-sr-ink hover:border-sr-brand"
                        >
                          3-Phase View
                        </button>
                      </div>
                    </li>
                  <% end %>
                </ul>
              <% end %>
            </section>

            <section
              id="power-billing-panel"
              class="rounded-lg border border-sr-line bg-sr-surface p-4"
            >
              <h2 class="text-sm font-semibold uppercase tracking-wide text-sr-muted">
                kWh / Peak kW Billing Accounts
              </h2>
              <%= if @accounts == [] do %>
                <p class="mt-3 text-sm text-sr-muted">
                  No power billing accounts yet. Create one via <code class="font-mono">POST /api/v1/power/billing-accounts</code>.
                </p>
              <% else %>
                <div class="mt-3 space-y-2">
                  <%= for account <- @accounts do %>
                    <div
                      id={"power-account-#{account.id}"}
                      class="rounded-md border border-sr-line p-3"
                    >
                      <div class="flex items-center justify-between gap-2">
                        <span class="font-medium text-sr-ink">{account.name}</span>
                        <span class="rounded border border-sr-line px-1.5 py-0.5 text-xs font-mono text-sr-muted">
                          {account.scope_kind}: {account.scope_ref}
                        </span>
                      </div>
                      <div class="mt-1 text-xs text-sr-muted">
                        {account.customer_name} &middot; Commit {Decimal.to_string(
                          account.commitment_kw
                        )} kW &middot; {account.currency} {Decimal.to_string(account.kwh_rate)}/kWh
                      </div>
                    </div>
                  <% end %>
                </div>
              <% end %>
            </section>
          </div>

          <%= if @device_power do %>
            <section
              id="device-power-overview"
              class="rounded-lg border border-sr-line bg-sr-surface p-4"
            >
              <div class="flex items-center justify-between">
                <h2 class="text-sm font-semibold uppercase tracking-wide text-sr-muted">
                  3-Phase Device Power Overview &middot;
                  <span class="font-mono text-sr-ink">{@selected_device_uid}</span>
                </h2>
                <span class="rounded border border-sr-line px-2 py-0.5 text-xs text-sr-muted">
                  Phase imbalance: {@device_power.phase_imbalance_pct}%
                </span>
              </div>
              <div class="mt-3 grid grid-cols-1 gap-4 md:grid-cols-3">
                <div class="rounded-md border border-sr-line p-3">
                  <div class="text-xs font-semibold uppercase text-sr-muted">Input Phases</div>
                  <div class="mt-2 space-y-1 text-xs font-mono text-sr-ink">
                    <%= if @device_power.input_phases == [] do %>
                      <span class="text-sr-muted">No input telemetry</span>
                    <% else %>
                      <%= for p <- @device_power.input_phases do %>
                        <div>
                          Phase {p.phase}: {Map.get(p, :voltage_v, "-")} V / {Map.get(
                            p,
                            :current_a,
                            "-"
                          )} A
                        </div>
                      <% end %>
                    <% end %>
                  </div>
                </div>
                <div class="rounded-md border border-sr-line p-3">
                  <div class="text-xs font-semibold uppercase text-sr-muted">
                    DC Bus &amp; Battery
                  </div>
                  <div class="mt-2 space-y-1 text-xs font-mono text-sr-ink">
                    <%= for {k, v} <- Map.merge(@device_power.dc_bus, @device_power.battery) do %>
                      <div>{k}: {v}</div>
                    <% end %>
                  </div>
                </div>
                <div class="rounded-md border border-sr-line p-3">
                  <div class="text-xs font-semibold uppercase text-sr-muted">Output Phases</div>
                  <div class="mt-2 space-y-1 text-xs font-mono text-sr-ink">
                    <%= if @device_power.output_phases == [] do %>
                      <span class="text-sr-muted">No output telemetry</span>
                    <% else %>
                      <%= for p <- @device_power.output_phases do %>
                        <div>
                          Phase {p.phase}: {Map.get(p, :voltage_v, "-")} V / {Map.get(
                            p,
                            :current_a,
                            "-"
                          )} A / {Map.get(p, :power_w, "-")} W
                        </div>
                      <% end %>
                    <% end %>
                  </div>
                </div>
              </div>
            </section>
          <% end %>
        <% end %>
      </div>
    </Layouts.app>
    """
  end

  defp load_data(socket) do
    actor = actor_from(socket)

    edges =
      case PowerService.list_topology_edges(actor: actor) do
        {:ok, list} -> list
        _ -> []
      end

    accounts =
      case PowerService.list_billing_accounts(actor: actor) do
        {:ok, list} -> list
        _ -> []
      end

    socket
    |> assign(:edges, edges)
    |> assign(:accounts, accounts)
  end

  defp actor_from(socket) do
    case socket.assigns[:current_scope] do
      %{user: user} = scope when not is_nil(user) ->
        %{
          id: user.id,
          role: user.role,
          email: user.email,
          permissions: scope_permissions(scope)
        }

      _ ->
        nil
    end
  end

  defp scope_permissions(%{permissions: %MapSet{} = perms}), do: perms
  defp scope_permissions(%{user: user}), do: CoreRBAC.permissions_for_user(user)

  defp has_permission?(%{permissions: %MapSet{} = perms}, key), do: CoreRBAC.Catalog.holds?(perms, key)

  defp has_permission?(%{user: user}, key) when not is_nil(user), do: CoreRBAC.has_permission?(user, key)

  defp has_permission?(_, _), do: false
end
