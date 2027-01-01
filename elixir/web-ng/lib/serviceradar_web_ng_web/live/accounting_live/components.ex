defmodule ServiceRadarWebNGWeb.AccountingLive.Components do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.AccountingLive.Charts
  alias ServiceRadarWebNGWeb.AccountingLive.Data

  attr :accounts, :list, required: true
  attr :selected_account, :any, required: true

  def accounts_panel(assigns) do
    ~H"""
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
                {account.customer_name} &middot; CDR {Charts.format_bps(account.commitment_bps)}
              </div>
            </button>
          <% end %>
        <% end %>
      </div>
    </section>
    """
  end

  attr :selected_account, :any, required: true
  attr :comparison, :any, required: true
  attr :periods, :list, required: true
  attr :can_send?, :boolean, required: true

  def periods_panel(assigns) do
    ~H"""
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
            <span>
              In Total:
              <strong class="text-sr-ink">{Charts.format_bytes(@comparison.total_in_bytes)}</strong>
            </span>
            <span>
              Out Total:
              <strong class="text-sr-ink">{Charts.format_bytes(@comparison.total_out_bytes)}</strong>
            </span>
            <span>
              Peak 95th:
              <strong class="text-sr-ink">
                {Charts.format_bps(@comparison.max_p95_billable_bps)}
              </strong>
            </span>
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
            <%= for {bar, idx} <- Enum.with_index(Charts.period_bars(@periods)) do %>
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
              <title>Period {idx + 1}: {bar.label} - {Charts.format_bps(bar.bps)}</title>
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
                    {Charts.format_bps(period.p95_billable_bps)}
                  </td>
                  <td class="py-2 pr-3 font-mono text-xs text-sr-ink">
                    {Charts.format_bytes(period.total_in_bytes)}
                  </td>
                  <td class="py-2 pr-3 font-mono text-xs text-sr-ink">
                    {Charts.format_bytes(period.total_out_bytes)}
                  </td>
                  <td class="py-2 pr-3">
                    <%= if period.overage_bps > 0 do %>
                      <span class="rounded bg-red-500/15 px-2 py-0.5 text-xs font-medium text-red-600">
                        +{Charts.format_bps(period.overage_bps)}
                      </span>
                    <% else %>
                      <span class="rounded bg-emerald-500/15 px-2 py-0.5 text-xs font-medium text-emerald-600">
                        Within {Charts.format_bps(period.commitment_bps)}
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
    """
  end

  attr :selected_account, :any, required: true
  attr :selected_group, :any, required: true
  attr :selected_interface, :any, required: true
  attr :dual_axis, :any, required: true

  def dual_axis_panel(assigns) do
    ~H"""
    <section
      id="dual-axis-panel"
      class="rounded-lg border border-sr-line bg-sr-surface p-4 space-y-3"
    >
      <div class="flex flex-wrap items-center justify-between gap-2">
        <h2 class="text-sm font-semibold uppercase tracking-wide text-sr-muted">
          Dual-Axis Interface Traffic &amp; Errors/Discards
        </h2>
        <div class="flex flex-wrap gap-2">
          <%= for iface <- Data.selectable_interfaces(@selected_account, @selected_group) do %>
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
              points={Charts.series_polyline(@dual_axis.points, :in_bps, 600, 120, 20, 10)}
            />
            <polyline
              fill="none"
              stroke="#10b981"
              stroke-width="1.6"
              points={Charts.series_polyline(@dual_axis.points, :out_bps, 600, 120, 20, 10)}
            />
            <polyline
              fill="none"
              stroke="#dc2626"
              stroke-width="1.5"
              stroke-dasharray="4 2"
              points={Charts.dual_axis_error_polyline(@dual_axis.points, 600, 120, 20, 10)}
            />
          </svg>
        </div>
      <% else %>
        <p class="text-sm text-sr-muted">
          Select a member interface to view traffic throughput paired with error and discard rates.
        </p>
      <% end %>
    </section>
    """
  end

  attr :period, :map, required: true
  attr :form, :any, required: true

  def email_modal(assigns) do
    ~H"""
    <div
      id="email-statement-modal"
      class="fixed inset-0 z-50 flex items-center justify-center bg-black/50 p-4"
    >
      <div class="w-full max-w-lg rounded-lg border border-sr-line bg-sr-surface p-6 shadow-xl">
        <h3 class="text-lg font-semibold text-sr-ink">Email PDF Usage Statement</h3>
        <p class="mt-1 font-mono text-xs text-sr-muted">
          Period: {Date.to_iso8601(DateTime.to_date(@period.period_start))} &middot; SHA-256: {String.slice(
            @period.statement_sha256 || "",
            0,
            16
          )}...
        </p>
        <.form
          for={@form}
          id="email-statement-form"
          phx-submit="send_statement_email"
          class="mt-4 space-y-4"
        >
          <.input
            field={@form[:recipients]}
            type="text"
            label="Recipients (comma-separated)"
            placeholder="billing@example.net, noc@example.net"
          />
          <.input
            field={@form[:notes]}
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
    """
  end
end
