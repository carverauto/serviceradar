defmodule ServiceRadarWebNGWeb.AccountingLive.Index do
  @moduledoc """
  Traffic Accounting & 95th-Percentile Billing LiveView.

  Delegates all reads, calculations, PDF retrieval, and email dispatch to
  the shared `ServiceRadar.Accounting` domain services under `accounting.view`,
  `accounting.manage`, and `accounting.statements.send` RBAC checks.
  """

  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadar.Accounting.StatementDispatch
  alias ServiceRadar.Accounting.TrafficService
  alias ServiceRadar.Identity.RBAC, as: CoreRBAC

  @impl true
  def mount(_params, _session, socket) do
    scope = socket.assigns[:current_scope]
    can_view? = has_permission?(scope, "accounting.view")
    can_manage? = has_permission?(scope, "accounting.manage")
    can_send? = has_permission?(scope, "accounting.statements.send")

    socket =
      socket
      |> assign(:page_title, "Traffic Accounting")
      |> assign(:current_path, "/accounting")
      |> assign(:srql, %{enabled: false, page_path: "/accounting"})
      |> assign(:can_view?, can_view?)
      |> assign(:can_manage?, can_manage?)
      |> assign(:can_send?, can_send?)
      |> assign(:accounts, [])
      |> assign(:selected_account, nil)
      |> assign(:comparison, nil)
      |> assign(:periods, [])
      |> assign(:backbone_groups, [])
      |> assign(:selected_group, nil)
      |> assign(:backbone_series, nil)
      |> assign(:selected_interface, nil)
      |> assign(:dual_axis, nil)
      |> assign(:load_error, nil)
      |> assign(:telemetry_error, nil)
      |> assign(:email_modal_period, nil)
      |> assign(:email_form, to_form(%{"recipients" => "", "notes" => ""}, as: :statement))

    socket =
      if connected?(socket) and can_view? do
        load_data(socket)
      else
        socket
      end

    {:ok, socket}
  end

  @impl true
  def handle_event("select_account", %{"id" => id}, socket) do
    if socket.assigns.can_view? do
      actor = actor_from(socket)

      case TrafficService.get_account(id, actor: actor) do
        {:ok, account} ->
          socket =
            socket
            |> assign(:selected_account, account)
            |> load_account_comparison(account.id, actor)
            |> maybe_load_first_interface(account)

          {:noreply, socket}

        {:error, :not_found} ->
          {:noreply, put_flash(socket, :error, "Billing account not found.")}

        {:error, reason} ->
          {:noreply, assign(socket, :load_error, "Unable to load billing account: #{inspect(reason)}")}
      end
    else
      {:noreply, put_flash(socket, :error, "Not authorized to view billing accounts.")}
    end
  end

  @impl true
  def handle_event("select_backbone_group", %{"id" => id}, socket) do
    if socket.assigns.can_view? do
      group = Enum.find(socket.assigns.backbone_groups, &(&1.id == id))

      if group do
        {:noreply, load_backbone_series(assign(socket, :selected_group, group), actor_from(socket))}
      else
        {:noreply, put_flash(socket, :error, "Backbone group not found.")}
      end
    else
      {:noreply, put_flash(socket, :error, "Not authorized to view backbone analytics.")}
    end
  end

  @impl true
  def handle_event("select_interface", %{"device_uid" => device_uid, "uid" => uid}, socket) do
    if socket.assigns.can_view? do
      {:noreply, load_dual_axis(socket, device_uid, uid)}
    else
      {:noreply, put_flash(socket, :error, "Not authorized to view interface analytics.")}
    end
  end

  @impl true
  def handle_event("open_email_modal", %{"period_id" => period_id}, socket) do
    if socket.assigns.can_send? do
      period = Enum.find(socket.assigns.periods, &(&1.id == period_id))

      default_recipients =
        case socket.assigns.selected_account do
          %{recipient_emails: emails} when is_list(emails) -> Enum.join(emails, ", ")
          _ -> ""
        end

      {:noreply,
       socket
       |> assign(:email_modal_period, period)
       |> assign(:email_form, to_form(%{"recipients" => default_recipients, "notes" => ""}, as: :statement))}
    else
      {:noreply, put_flash(socket, :error, "Not authorized to email usage statements.")}
    end
  end

  @impl true
  def handle_event("close_email_modal", _params, socket) do
    {:noreply, assign(socket, :email_modal_period, nil)}
  end

  @impl true
  def handle_event("send_statement_email", %{"statement" => params}, socket) do
    with true <- socket.assigns.can_send?,
         %{} = period <- socket.assigns.email_modal_period,
         recipients = parse_recipients(Map.get(params, "recipients", "")),
         notes = Map.get(params, "notes", ""),
         {:ok, _audit} <-
           StatementDispatch.send_statement_email(period, recipients,
             actor: actor_from(socket),
             notes: notes
           ) do
      {:noreply,
       socket
       |> assign(:email_modal_period, nil)
       |> load_data()
       |> put_flash(:info, "Usage statement dispatched.")}
    else
      false ->
        {:noreply, put_flash(socket, :error, "Not authorized to email usage statements.")}

      nil ->
        {:noreply, put_flash(socket, :error, "No billing period selected.")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Unable to send statement: #{inspect(reason)}")}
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
              Traffic Accounting &amp; 95th-Percentile Billing
            </h1>
            <p class="mt-1 text-sm text-sr-muted">
              Exact discrete nearest-rank 95th-percentile over aligned 5-minute UTC port buckets.
            </p>
          </div>
          <div class="flex items-center gap-2">
            <.link
              navigate={~p"/power"}
              class="inline-flex items-center gap-2 rounded-sr-control border border-sr-line bg-sr-surface px-3 py-1.5 text-sm font-medium text-sr-ink hover:bg-sr-surface-alt"
            >
              <.icon name="hero-bolt" class="h-4 w-4 text-sr-brand" /> Datacenter Power
            </.link>
          </div>
        </div>

        <%= if @load_error do %>
          <div
            id="accounting-load-error"
            class="rounded-lg border border-red-500/40 bg-red-500/10 p-4 text-sm text-red-700"
          >
            {@load_error}
          </div>
        <% end %>

        <%= if @telemetry_error do %>
          <div
            id="accounting-telemetry-error"
            class="rounded-lg border border-amber-500/40 bg-amber-500/10 p-4 text-sm text-amber-800"
          >
            {@telemetry_error}
          </div>
        <% end %>

        <%= if not @can_view? do %>
          <div
            id="accounting-unauthorized"
            class="rounded-lg border border-sr-line bg-sr-surface p-6 text-sm text-sr-muted"
          >
            You do not have <code class="font-mono">accounting.view</code> permission.
          </div>
        <% else %>
          <div class="grid grid-cols-1 gap-6 lg:grid-cols-3">
            <section
              id="billing-accounts-panel"
              class="rounded-lg border border-sr-line bg-sr-surface p-4 lg:col-span-1"
            >
              <h2 class="text-sm font-semibold uppercase tracking-wide text-sr-muted">
                Billing Accounts
              </h2>
              <div class="mt-3 space-y-2">
                <%= if @accounts == [] do %>
                  <p class="text-sm text-sr-muted">
                    No billing accounts yet. Create one via <code class="font-mono">POST /api/v1/billing/accounts</code>.
                  </p>
                <% else %>
                  <%= for account <- @accounts do %>
                    <button
                      id={"billing-account-#{account.id}"}
                      type="button"
                      phx-click="select_account"
                      phx-value-id={account.id}
                      class={[
                        "w-full rounded-md border px-3 py-2 text-left transition",
                        if(@selected_account && @selected_account.id == account.id,
                          do: "border-sr-brand bg-sr-brand/10",
                          else: "border-sr-line bg-sr-surface hover:border-sr-brand/50"
                        )
                      ]}
                    >
                      <div class="flex items-center justify-between gap-2">
                        <span class="font-medium text-sr-ink">{account.name}</span>
                        <span class="rounded border border-sr-line px-1.5 py-0.5 font-mono text-xs text-sr-muted">
                          {account.calculation_method}
                        </span>
                      </div>
                      <div class="mt-1 text-xs text-sr-muted">
                        {account.customer_name} &middot; CDR {format_bps(account.commitment_bps)}
                      </div>
                    </button>
                  <% end %>
                <% end %>
              </div>
            </section>

            <section
              id="billing-periods-panel"
              class="rounded-lg border border-sr-line bg-sr-surface p-4 lg:col-span-2"
            >
              <div class="flex flex-wrap items-center justify-between gap-2">
                <h2 class="text-sm font-semibold uppercase tracking-wide text-sr-muted">
                  Current &amp; 12-Prior Period Comparison
                  <%= if @selected_account do %>
                    &middot; <span class="text-sr-ink">{@selected_account.name}</span>
                  <% end %>
                </h2>
                <%= if @comparison do %>
                  <div class="flex flex-wrap items-center gap-3 text-xs text-sr-muted">
                    <span>In Total:
                    <strong class="text-sr-ink">{format_bytes(@comparison.total_in_bytes)}</strong></span>
                    <span>Out Total:
                    <strong class="text-sr-ink">{format_bytes(@comparison.total_out_bytes)}</strong></span>
                    <span>Peak 95th:
                    <strong class="text-sr-ink">{format_bps(@comparison.max_p95_billable_bps)}</strong></span>
                  </div>
                <% end %>
              </div>

              <%= if @periods == [] do %>
                <p class="mt-4 text-sm text-sr-muted">
                  No billing periods recorded for this account yet.
                </p>
              <% else %>
                <div
                  id="period-comparison-chart"
                  class="mt-3 rounded-md border border-sr-line bg-sr-surface-alt/40 p-3"
                >
                  <svg
                    viewBox="0 0 640 120"
                    class="h-28 w-full"
                    role="img"
                    aria-label="12-period billable comparison"
                  >
                    <%= for {bar, idx} <- Enum.with_index(period_bars(@periods)) do %>
                      <rect
                        x={bar.x}
                        y={bar.y}
                        width={bar.w}
                        height={bar.h}
                        rx="2"
                        fill={if(bar.overage?, do: "#dc2626", else: "#2563eb")}
                      />
                      <text
                        x={bar.x + bar.w / 2}
                        y="114"
                        text-anchor="middle"
                        font-size="8"
                        fill="#64748b"
                      >
                        {bar.label}
                      </text>
                      <title>Period {idx + 1}: {bar.label} - {format_bps(bar.bps)}</title>
                    <% end %>
                  </svg>
                </div>

                <div class="mt-3 overflow-x-auto">
                  <table class="w-full text-left text-sm">
                    <thead class="border-b border-sr-line text-xs uppercase text-sr-muted">
                      <tr>
                        <th class="py-2 pr-3">Period</th>
                        <th class="py-2 pr-3">95th Billable</th>
                        <th class="py-2 pr-3">In Transfer</th>
                        <th class="py-2 pr-3">Out Transfer</th>
                        <th class="py-2 pr-3">CDR / Overage</th>
                        <th class="py-2 pr-3">Buckets</th>
                        <th class="py-2 text-right">Statement</th>
                      </tr>
                    </thead>
                    <tbody class="divide-y divide-sr-line">
                      <%= for period <- @periods do %>
                        <tr id={"billing-period-#{period.id}"}>
                          <td class="py-2 pr-3 font-mono text-xs text-sr-ink">
                            {Date.to_iso8601(DateTime.to_date(period.period_start))}
                          </td>
                          <td class="py-2 pr-3 font-medium text-sr-ink">
                            {format_bps(period.p95_billable_bps)}
                          </td>
                          <td class="py-2 pr-3 font-mono text-xs text-sr-ink">
                            {format_bytes(period.total_in_bytes)}
                          </td>
                          <td class="py-2 pr-3 font-mono text-xs text-sr-ink">
                            {format_bytes(period.total_out_bytes)}
                          </td>
                          <td class="py-2 pr-3">
                            <%= if period.overage_bps > 0 do %>
                              <span class="rounded bg-red-500/15 px-2 py-0.5 text-xs font-medium text-red-600">
                                +{format_bps(period.overage_bps)}
                              </span>
                            <% else %>
                              <span class="rounded bg-emerald-500/15 px-2 py-0.5 text-xs font-medium text-emerald-600">
                                Within {format_bps(period.commitment_bps)}
                              </span>
                            <% end %>
                          </td>
                          <td class="py-2 pr-3 font-mono text-xs text-sr-muted">
                            {period.observed_bucket_count}/{period.expected_bucket_count}
                            <%= if period.incomplete_bucket_count > 0 do %>
                              <span class="text-amber-600">({period.incomplete_bucket_count} inc)</span>
                            <% end %>
                          </td>
                          <td class="py-2 text-right">
                            <%= if period.status == "closed" do %>
                              <div class="inline-flex items-center gap-2">
                                <a
                                  href={"/api/v1/billing/periods/#{period.id}/statement.pdf"}
                                  class="rounded border border-sr-line px-2 py-1 text-xs font-medium text-sr-ink hover:border-sr-brand"
                                >
                                  PDF
                                </a>
                                <%= if @can_send? do %>
                                  <button
                                    type="button"
                                    phx-click="open_email_modal"
                                    phx-value-period_id={period.id}
                                    class="rounded bg-sr-brand px-2 py-1 text-xs font-medium text-white hover:opacity-90"
                                  >
                                    Email
                                  </button>
                                <% end %>
                              </div>
                            <% else %>
                              <span class="text-xs text-sr-muted">Open</span>
                            <% end %>
                          </td>
                        </tr>
                      <% end %>
                    </tbody>
                  </table>
                </div>
              <% end %>
            </section>
          </div>

          <section
            id="backbone-groups-panel"
            class="rounded-lg border border-sr-line bg-sr-surface p-4 space-y-4"
          >
            <div class="flex flex-wrap items-center justify-between gap-2">
              <h2 class="text-sm font-semibold uppercase tracking-wide text-sr-muted">
                Aggregated Backbone Capacity &amp; Arc Gauges
              </h2>
              <div class="flex flex-wrap gap-2">
                <%= for group <- @backbone_groups do %>
                  <button
                    id={"backbone-group-#{group.id}"}
                    type="button"
                    phx-click="select_backbone_group"
                    phx-value-id={group.id}
                    class={[
                      "rounded-md border px-2.5 py-1 text-xs font-medium transition",
                      if(@selected_group && @selected_group.id == group.id,
                        do: "border-sr-brand bg-sr-brand/10 text-sr-ink",
                        else: "border-sr-line text-sr-muted hover:border-sr-brand/50"
                      )
                    ]}
                  >
                    {group.name}
                  </button>
                <% end %>
              </div>
            </div>

            <%= if @backbone_groups == [] do %>
              <p class="text-sm text-sr-muted">
                No backbone groups configured. Create groups via <code class="font-mono">POST /api/v1/accounting/backbone-groups</code>.
              </p>
            <% else %>
              <%= if @backbone_series do %>
                <div class="grid grid-cols-1 gap-4 md:grid-cols-3 lg:grid-cols-6">
                  <div class="rounded-md border border-sr-line p-3">
                    <div class="text-xs uppercase text-sr-muted">Combined Now (In / Out)</div>
                    <div class="mt-1 text-sm font-semibold text-sr-ink">
                      {format_bps(@backbone_series.combined.now_in_bps)} / {format_bps(
                        @backbone_series.combined.now_out_bps
                      )}
                    </div>
                  </div>
                  <div class="rounded-md border border-sr-line p-3">
                    <div class="text-xs uppercase text-sr-muted">Combined Avg (In / Out)</div>
                    <div class="mt-1 text-sm font-semibold text-sr-ink">
                      {format_bps(@backbone_series.combined.avg_in_bps)} / {format_bps(
                        @backbone_series.combined.avg_out_bps
                      )}
                    </div>
                  </div>
                  <div class="rounded-md border border-sr-line p-3">
                    <div class="text-xs uppercase text-sr-muted">Combined Max (In / Out)</div>
                    <div class="mt-1 text-sm font-semibold text-sr-ink">
                      {format_bps(@backbone_series.combined.max_in_bps)} / {format_bps(
                        @backbone_series.combined.max_out_bps
                      )}
                    </div>
                  </div>
                  <div class="rounded-md border border-sr-line p-3">
                    <div class="text-xs uppercase text-sr-muted">Combined 95th Billable</div>
                    <div class="mt-1 text-sm font-semibold text-sr-ink">
                      {format_bps(@backbone_series.combined.p95_billable_bps)}
                    </div>
                  </div>
                  <div class="rounded-md border border-sr-line p-3">
                    <div class="text-xs uppercase text-sr-muted">Combined Total Transfer</div>
                    <div class="mt-1 text-sm font-semibold text-sr-ink">
                      {format_bytes(@backbone_series.combined.total_in_bytes)} / {format_bytes(
                        @backbone_series.combined.total_out_bytes
                      )}
                    </div>
                  </div>
                  <div
                    id="backbone-arc-gauge"
                    class="rounded-md border border-sr-line p-3 flex items-center justify-between"
                  >
                    <div>
                      <div class="text-xs uppercase text-sr-muted">95th / Peak Ratio</div>
                      <div class="mt-1 text-sm font-semibold text-sr-ink">
                        {backbone_utilization_pct(@backbone_series)}%
                      </div>
                    </div>
                    <svg
                      viewBox="0 0 100 60"
                      class="h-12 w-20"
                      role="img"
                      aria-label="Utilization arc gauge"
                    >
                      <path
                        d="M 10 50 A 40 40 0 0 1 90 50"
                        fill="none"
                        stroke="#cbd5e1"
                        stroke-width="8"
                        stroke-linecap="round"
                      />
                      <path
                        d={arc_svg_path(backbone_utilization_pct(@backbone_series))}
                        fill="none"
                        stroke="#2563eb"
                        stroke-width="8"
                        stroke-linecap="round"
                      />
                    </svg>
                  </div>
                </div>

                <div
                  id="backbone-stacked-chart"
                  class="rounded-md border border-sr-line bg-sr-surface-alt/40 p-3"
                >
                  <div class="mb-2 flex flex-wrap items-center justify-between gap-2 text-xs text-sr-muted">
                    <span class="font-medium">
                      Stacked Per-Link Throughput (Inbound above / Outbound below baseline)
                    </span>
                    <div class="flex flex-wrap items-center gap-3">
                      <%= for layer <- stacked_link_layers(@backbone_series) do %>
                        <span class="inline-flex items-center gap-1 font-mono text-[11px]">
                          <span
                            class="inline-block h-2.5 w-2.5 rounded-sm"
                            style={"background-color:#{layer.in_color}"}
                          />
                          <span
                            class="inline-block h-2.5 w-2.5 rounded-sm"
                            style={"background-color:#{layer.out_color}"}
                          />
                          {layer.port_key}
                        </span>
                      <% end %>
                    </div>
                  </div>
                  <svg
                    viewBox="0 0 640 170"
                    class="h-44 w-full"
                    role="img"
                    aria-label="Stacked per-link backbone throughput chart"
                  >
                    <rect
                      x="20"
                      y="10"
                      width="600"
                      height="150"
                      fill="none"
                      stroke="#cbd5e1"
                      stroke-width="0.75"
                    />
                    <line
                      x1="20"
                      y1="85"
                      x2="620"
                      y2="85"
                      stroke="#94a3b8"
                      stroke-width="0.75"
                      stroke-dasharray="3 3"
                    />
                    <%= for layer <- stacked_link_layers(@backbone_series) do %>
                      <polygon
                        data-link-stack={layer.port_key}
                        data-direction="in"
                        fill={layer.in_color}
                        fill-opacity="0.7"
                        stroke={layer.in_color}
                        stroke-width="1"
                        points={layer.in_points}
                      />
                      <polygon
                        data-link-stack={layer.port_key}
                        data-direction="out"
                        fill={layer.out_color}
                        fill-opacity="0.7"
                        stroke={layer.out_color}
                        stroke-width="1"
                        points={layer.out_points}
                      />
                    <% end %>
                  </svg>
                </div>

                <div class="overflow-x-auto">
                  <table class="w-full text-left text-xs">
                    <thead class="border-b border-sr-line uppercase text-sr-muted">
                      <tr>
                        <th class="py-2 pr-3">Link</th>
                        <th class="py-2 pr-3">Now (In / Out)</th>
                        <th class="py-2 pr-3">Avg (In / Out)</th>
                        <th class="py-2 pr-3">Max (In / Out)</th>
                        <th class="py-2 pr-3">95th</th>
                        <th class="py-2">Total Transfer</th>
                      </tr>
                    </thead>
                    <tbody class="divide-y divide-sr-line">
                      <%= for link <- @backbone_series.links do %>
                        <tr>
                          <td class="py-2 pr-3 font-mono text-sr-ink">{link.port_key}</td>
                          <td class="py-2 pr-3">
                            {format_bps(link.now_in_bps)} / {format_bps(link.now_out_bps)}
                          </td>
                          <td class="py-2 pr-3">
                            {format_bps(link.avg_in_bps)} / {format_bps(link.avg_out_bps)}
                          </td>
                          <td class="py-2 pr-3">
                            {format_bps(link.max_in_bps)} / {format_bps(link.max_out_bps)}
                          </td>
                          <td class="py-2 pr-3 font-medium">{format_bps(link.p95_billable_bps)}</td>
                          <td class="py-2">
                            {format_bytes(link.total_in_bytes + link.total_out_bytes)}
                          </td>
                        </tr>
                      <% end %>
                    </tbody>
                    <tfoot class="border-t-2 border-sr-line font-semibold text-sr-ink">
                      <tr id="backbone-combined-row">
                        <td class="py-2 pr-3">Combined</td>
                        <td class="py-2 pr-3">
                          {format_bps(@backbone_series.combined.now_in_bps)} / {format_bps(
                            @backbone_series.combined.now_out_bps
                          )}
                        </td>
                        <td class="py-2 pr-3">
                          {format_bps(@backbone_series.combined.avg_in_bps)} / {format_bps(
                            @backbone_series.combined.avg_out_bps
                          )}
                        </td>
                        <td class="py-2 pr-3">
                          {format_bps(@backbone_series.combined.max_in_bps)} / {format_bps(
                            @backbone_series.combined.max_out_bps
                          )}
                        </td>
                        <td class="py-2 pr-3">
                          {format_bps(@backbone_series.combined.p95_billable_bps)}
                        </td>
                        <td class="py-2">
                          {format_bytes(
                            @backbone_series.combined.total_in_bytes +
                              @backbone_series.combined.total_out_bytes
                          )}
                        </td>
                      </tr>
                    </tfoot>
                  </table>
                </div>
              <% end %>
            <% end %>
          </section>

          <section
            id="dual-axis-panel"
            class="rounded-lg border border-sr-line bg-sr-surface p-4 space-y-3"
          >
            <div class="flex flex-wrap items-center justify-between gap-2">
              <h2 class="text-sm font-semibold uppercase tracking-wide text-sr-muted">
                Dual-Axis Interface Traffic &amp; Errors/Discards
              </h2>
              <div class="flex flex-wrap gap-2">
                <%= for iface <- selectable_interfaces(@selected_account, @selected_group) do %>
                  <button
                    type="button"
                    phx-click="select_interface"
                    phx-value-device_uid={iface.device_uid}
                    phx-value-uid={iface.interface_uid}
                    class={[
                      "rounded-md border px-2 py-0.5 font-mono text-xs",
                      if(@selected_interface == iface,
                        do: "border-sr-brand bg-sr-brand/10 text-sr-ink",
                        else: "border-sr-line text-sr-muted hover:border-sr-brand/50"
                      )
                    ]}
                  >
                    {iface.device_uid}:{iface.interface_uid}
                  </button>
                <% end %>
              </div>
            </div>

            <%= if @dual_axis && @dual_axis.points != [] do %>
              <div
                id="dual-axis-chart"
                class="rounded-md border border-sr-line bg-sr-surface-alt/40 p-3"
              >
                <div class="mb-2 flex items-center justify-between text-xs text-sr-muted">
                  <span>Left axis: Traffic (bps) &middot; Blue In / Green Out</span>
                  <span>Right axis: Errors &amp; Discards (pkt/s) &middot; Red</span>
                </div>
                <svg
                  viewBox="0 0 640 150"
                  class="h-36 w-full"
                  role="img"
                  aria-label="Dual-axis traffic and error rate chart"
                >
                  <rect
                    x="20"
                    y="10"
                    width="600"
                    height="120"
                    fill="none"
                    stroke="#cbd5e1"
                    stroke-width="0.75"
                  />
                  <polyline
                    fill="none"
                    stroke="#2563eb"
                    stroke-width="2"
                    points={series_polyline(@dual_axis.points, :in_bps, 600, 120, 20, 10)}
                  />
                  <polyline
                    fill="none"
                    stroke="#10b981"
                    stroke-width="1.6"
                    points={series_polyline(@dual_axis.points, :out_bps, 600, 120, 20, 10)}
                  />
                  <polyline
                    fill="none"
                    stroke="#dc2626"
                    stroke-width="1.5"
                    stroke-dasharray="4 2"
                    points={dual_axis_error_polyline(@dual_axis.points, 600, 120, 20, 10)}
                  />
                </svg>
              </div>
            <% else %>
              <p class="text-sm text-sr-muted">
                Select a member interface to view traffic throughput paired with error and discard rates.
              </p>
            <% end %>
          </section>

          <%= if @email_modal_period do %>
            <div
              id="email-statement-modal"
              class="fixed inset-0 z-50 flex items-center justify-center bg-black/50 p-4"
            >
              <div class="w-full max-w-lg rounded-lg border border-sr-line bg-sr-surface p-6 shadow-xl">
                <h3 class="text-lg font-semibold text-sr-ink">Email PDF Usage Statement</h3>
                <p class="mt-1 font-mono text-xs text-sr-muted">
                  Period: {Date.to_iso8601(DateTime.to_date(@email_modal_period.period_start))} &middot; SHA-256: {String.slice(
                    @email_modal_period.statement_sha256 || "",
                    0,
                    16
                  )}...
                </p>
                <.form
                  for={@email_form}
                  id="email-statement-form"
                  phx-submit="send_statement_email"
                  class="mt-4 space-y-4"
                >
                  <.input
                    field={@email_form[:recipients]}
                    type="text"
                    label="Recipients (comma-separated)"
                    placeholder="billing@example.net, noc@example.net"
                  />
                  <.input
                    field={@email_form[:notes]}
                    type="textarea"
                    label="Notes"
                    placeholder="Optional note included in email body"
                  />
                  <div class="flex justify-end gap-2">
                    <button
                      type="button"
                      phx-click="close_email_modal"
                      class="rounded-sr-control border border-sr-line px-3 py-1.5 text-sm text-sr-ink"
                    >
                      Cancel
                    </button>
                    <button
                      type="submit"
                      class="rounded-sr-control bg-sr-brand px-3 py-1.5 text-sm font-medium text-white"
                    >
                      Send Statement
                    </button>
                  </div>
                </.form>
              </div>
            </div>
          <% end %>
        <% end %>
      </div>
    </Layouts.app>
    """
  end

  defp load_data(socket) do
    actor = actor_from(socket)

    {accounts, accounts_err} =
      case TrafficService.list_accounts(actor: actor) do
        {:ok, list} -> {list, nil}
        {:error, reason} -> {[], "Unable to load billing accounts: #{inspect(reason)}"}
      end

    {groups, groups_err} =
      case TrafficService.list_backbone_groups(actor: actor) do
        {:ok, list} -> {list, nil}
        {:error, reason} -> {[], "Unable to load backbone groups: #{inspect(reason)}"}
      end

    selected = socket.assigns[:selected_account] || List.first(accounts)
    selected_group = socket.assigns[:selected_group] || List.first(groups)

    socket =
      socket
      |> assign(:accounts, accounts)
      |> assign(:selected_account, selected)
      |> assign(:backbone_groups, groups)
      |> assign(:selected_group, selected_group)
      |> assign(:load_error, accounts_err || groups_err)
      |> assign(:telemetry_error, nil)

    socket =
      if selected do
        socket
        |> load_account_comparison(selected.id, actor)
        |> maybe_load_first_interface(selected)
      else
        socket |> assign(:comparison, nil) |> assign(:periods, [])
      end

    if selected_group do
      load_backbone_series(socket, actor)
    else
      assign(socket, :backbone_series, nil)
    end
  end

  defp load_account_comparison(socket, account_id, actor) do
    case TrafficService.twelve_period_comparison(account_id, actor: actor) do
      {:ok, comparison} ->
        socket
        |> assign(:comparison, comparison)
        |> assign(:periods, Enum.reverse(comparison.periods))

      {:error, reason} ->
        socket
        |> assign(:comparison, nil)
        |> assign(:periods, [])
        |> assign(:load_error, "Unable to load billing periods: #{inspect(reason)}")
    end
  end

  defp load_backbone_series(socket, actor) do
    group = socket.assigns.selected_group
    end_dt = DateTime.utc_now()
    start_dt = DateTime.shift(end_dt, day: -1)

    case TrafficService.backbone_group_series(group.id, start_dt, end_dt, actor: actor) do
      {:ok, series} ->
        socket
        |> assign(:backbone_series, series)
        |> assign(:telemetry_error, nil)

      {:error, reason} ->
        socket
        |> assign(:backbone_series, nil)
        |> assign(:telemetry_error, "Backbone telemetry unavailable: #{inspect(reason)}")
    end
  end

  defp maybe_load_first_interface(socket, account) do
    first_iface =
      case account.port_members do
        [%{device_uid: dev, interface_uid: uid} | _]
        when is_binary(dev) and dev != "" and is_binary(uid) and uid != "" ->
          {dev, uid}

        _ ->
          nil
      end

    case first_iface do
      {dev, uid} ->
        load_dual_axis(socket, dev, uid)

      nil ->
        socket |> assign(:selected_interface, nil) |> assign(:dual_axis, nil)
    end
  end

  defp load_dual_axis(socket, device_uid, interface_uid) do
    end_dt = DateTime.utc_now()
    start_dt = DateTime.shift(end_dt, day: -1)
    selected = %{device_uid: device_uid, interface_uid: interface_uid}

    case TrafficService.dual_axis_interface_series(interface_uid, start_dt, end_dt,
           device_uid: device_uid
         ) do
      {:ok, dual} ->
        socket
        |> assign(:selected_interface, selected)
        |> assign(:dual_axis, dual)
        |> assign(:telemetry_error, nil)

      {:error, reason} ->
        socket
        |> assign(:selected_interface, selected)
        |> assign(:dual_axis, nil)
        |> assign(:telemetry_error, "Interface telemetry unavailable: #{inspect(reason)}")
    end
  end

  defp selectable_interfaces(account, group) do
    account_ifaces =
      case account do
        %{port_members: list} when is_list(list) ->
          Enum.map(list, &%{device_uid: &1.device_uid, interface_uid: &1.interface_uid})

        _ ->
          []
      end

    group_ifaces =
      case group do
        %{members: %{"ports" => ports}} when is_list(ports) ->
          Enum.map(ports, fn p ->
            %{
              device_uid: Map.get(p, "device_uid", Map.get(p, :device_uid)),
              interface_uid: Map.get(p, "interface_uid", Map.get(p, :interface_uid))
            }
          end)

        _ ->
          []
      end

    (account_ifaces ++ group_ifaces)
    |> Enum.filter(fn %{device_uid: dev, interface_uid: iface} ->
      is_binary(dev) and dev != "" and is_binary(iface) and iface != ""
    end)
    |> Enum.uniq()
  end

  @in_stack_palette ["#2563eb", "#3b82f6", "#0284c7", "#6366f1", "#0ea5e9", "#1d4ed8"]
  @out_stack_palette ["#059669", "#10b981", "#14b8a6", "#16a34a", "#0d9488", "#047857"]

  defp stacked_link_layers(%{series: [], links: _}), do: []

  defp stacked_link_layers(%{series: combined_series, links: links})
       when is_list(combined_series) and is_list(links) do
    buckets = Enum.map(combined_series, & &1.bucket_start)
    count = length(buckets)

    max_in = combined_series |> Enum.map(& &1.in_bps) |> Enum.max(fn -> 1 end)
    max_out = combined_series |> Enum.map(& &1.out_bps) |> Enum.max(fn -> 1 end)
    scale_max = max(max(max_in, max_out), 1)

    xs =
      case count do
        1 ->
          [20.0, 620.0]

        n ->
          Enum.map(0..(n - 1), fn idx -> Float.round(20.0 + 600.0 * idx / (n - 1), 1) end)
      end

    zero_vec = List.duplicate(0.0, length(xs))

    {layers, _in_acc, _out_acc} =
      links
      |> Enum.with_index()
      |> Enum.reduce({[], zero_vec, zero_vec}, fn {link, idx}, {acc, base_in, base_out} ->
        by_bucket = Map.new(link.series || [], &{&1.bucket_start, &1})

        raw_in = Enum.map(buckets, fn b -> Map.get(by_bucket, b, %{in_bps: 0}).in_bps * 1.0 end)
        raw_out = Enum.map(buckets, fn b -> Map.get(by_bucket, b, %{out_bps: 0}).out_bps * 1.0 end)

        vals_in = if count == 1, do: [hd(raw_in), hd(raw_in)], else: raw_in
        vals_out = if count == 1, do: [hd(raw_out), hd(raw_out)], else: raw_out

        top_in = Enum.zip_with(base_in, vals_in, &(&1 + &2))
        top_out = Enum.zip_with(base_out, vals_out, &(&1 + &2))

        in_points = build_stack_polygon(xs, base_in, top_in, scale_max, :up)
        out_points = build_stack_polygon(xs, base_out, top_out, scale_max, :down)

        layer = %{
          port_key: link.port_key,
          in_color: Enum.at(@in_stack_palette, rem(idx, length(@in_stack_palette))),
          out_color: Enum.at(@out_stack_palette, rem(idx, length(@out_stack_palette))),
          in_points: in_points,
          out_points: out_points
        }

        {[layer | acc], top_in, top_out}
      end)

    Enum.reverse(layers)
  end

  defp stacked_link_layers(_), do: []

  defp build_stack_polygon(xs, base_vals, top_vals, scale_max, direction) do
    y_fn =
      case direction do
        :up -> fn v -> Float.round(85.0 - v / scale_max * 70.0, 1) end
        :down -> fn v -> Float.round(85.0 + v / scale_max * 70.0, 1) end
      end

    top_coords = Enum.zip_with(xs, top_vals, fn x, v -> "#{x},#{y_fn.(v)}" end)
    base_coords = xs |> Enum.zip_with(base_vals, fn x, v -> "#{x},#{y_fn.(v)}" end) |> Enum.reverse()
    Enum.join(top_coords ++ base_coords, " ")
  end

  defp period_bars(periods) do
    ordered = periods |> Enum.reverse() |> Enum.take(-13)
    max_bps = ordered |> Enum.map(& &1.p95_billable_bps) |> Enum.max(fn -> 1 end) |> max(1)
    slot_w = 600 / max(length(ordered), 1)
    bar_w = max(12.0, slot_w * 0.62)

    ordered
    |> Enum.with_index()
    |> Enum.map(fn {p, idx} ->
      h = max(3.0, p.p95_billable_bps / max_bps * 92.0)

      %{
        x: Float.round(20 + idx * slot_w + (slot_w - bar_w) / 2, 1),
        y: Float.round(102.0 - h, 1),
        w: Float.round(bar_w, 1),
        h: Float.round(h, 1),
        bps: p.p95_billable_bps,
        overage?: p.overage_bps > 0,
        label: p.period_start |> DateTime.to_date() |> Date.to_iso8601() |> String.slice(0, 7)
      }
    end)
  end

  defp backbone_utilization_pct(%{combined: %{p95_billable_bps: p95, max_in_bps: max_in, max_out_bps: max_out}}) do
    peak = max(max_in, max_out)

    if peak > 0 do
      Float.round(min(100.0, p95 / peak * 100.0), 1)
    else
      0.0
    end
  end

  defp backbone_utilization_pct(_), do: 0.0

  defp arc_svg_path(pct) do
    clamped = max(0.0, min(100.0, pct * 1.0))
    angle = :math.pi() * (1.0 - clamped / 100.0)
    x = Float.round(50.0 + 40.0 * :math.cos(angle), 2)
    y = Float.round(50.0 - 40.0 * :math.sin(angle), 2)
    "M 10 50 A 40 40 0 0 1 #{x} #{y}"
  end

  defp series_polyline(series, key, width, height, pad_x, pad_y) do
    vals = Enum.map(series, &Map.get(&1, key, 0))
    max_v = vals |> Enum.max(fn -> 1 end) |> max(1)
    count = max(length(vals) - 1, 1)

    vals
    |> Enum.with_index()
    |> Enum.map_join(" ", fn {val, idx} ->
      px = Float.round(pad_x + width * idx / count, 1)
      py = Float.round(pad_y + height - val / max_v * height, 1)
      "#{px},#{py}"
    end)
  end

  defp dual_axis_error_polyline(points, width, height, pad_x, pad_y) do
    vals =
      Enum.map(points, fn p ->
        Map.get(p, :in_errors_per_sec, 0.0) + Map.get(p, :out_errors_per_sec, 0.0) +
          Map.get(p, :in_discards_per_sec, 0.0) + Map.get(p, :out_discards_per_sec, 0.0)
      end)

    max_v = vals |> Enum.max(fn -> 1.0 end) |> max(0.001)
    count = max(length(vals) - 1, 1)

    vals
    |> Enum.with_index()
    |> Enum.map_join(" ", fn {val, idx} ->
      px = Float.round(pad_x + width * idx / count, 1)
      py = Float.round(pad_y + height - val / max_v * height, 1)
      "#{px},#{py}"
    end)
  end

  defp parse_recipients(raw) do
    raw
    |> to_string()
    |> String.split([",", ";", "\n"], trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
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

  defp format_bps(bps) when is_integer(bps) and bps >= 1_000_000_000, do: "#{Float.round(bps / 1_000_000_000, 2)} Gbps"

  defp format_bps(bps) when is_integer(bps) and bps >= 1_000_000, do: "#{Float.round(bps / 1_000_000, 2)} Mbps"

  defp format_bps(bps) when is_integer(bps) and bps >= 1_000, do: "#{Float.round(bps / 1_000, 1)} kbps"

  defp format_bps(bps) when is_integer(bps), do: "#{bps} bps"
  defp format_bps(_), do: "0 bps"

  defp format_bytes(bytes) when is_integer(bytes) and bytes >= 1_099_511_627_776,
    do: "#{Float.round(bytes / 1_099_511_627_776, 2)} TiB"

  defp format_bytes(bytes) when is_integer(bytes) and bytes >= 1_073_741_824,
    do: "#{Float.round(bytes / 1_073_741_824, 2)} GiB"

  defp format_bytes(bytes) when is_integer(bytes) and bytes >= 1_048_576, do: "#{Float.round(bytes / 1_048_576, 2)} MiB"

  defp format_bytes(bytes) when is_integer(bytes), do: "#{bytes} B"
  defp format_bytes(_), do: "0 B"
end
