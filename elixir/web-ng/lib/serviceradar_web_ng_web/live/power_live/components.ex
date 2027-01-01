defmodule ServiceRadarWebNGWeb.PowerLive.Components do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  attr :edges, :list, required: true

  def topology_panel(assigns) do
    ~H"""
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
                  <span class="rounded border border-sr-line px-1.5 py-0.5 text-sr-muted">
                    Phase {edge.phase}
                  </span>
                <% end %>
                <%= if edge.rated_kw do %>
                  <span class="text-sr-muted">{Decimal.to_string(edge.rated_kw)} kW</span>
                <% end %>
                <button
                  type="button"
                  phx-click="inspect_device"
                  phx-value-uid={edge.source_uid}
                  class="rounded border border-sr-line px-2 py-0.5 text-sr-ink hover:border-sr-brand"
                >
                  Source
                </button>
                <button
                  type="button"
                  phx-click="inspect_device"
                  phx-value-uid={edge.target_uid}
                  class="rounded border border-sr-line px-2 py-0.5 text-sr-ink hover:border-sr-brand"
                >
                  Target
                </button>
              </div>
            </li>
          <% end %>
        </ul>
      <% end %>
    </section>
    """
  end

  attr :accounts, :list, required: true
  attr :selected_account, :any, required: true

  def billing_accounts_panel(assigns) do
    ~H"""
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
            <button
              id={"power-account-#{account.id}"}
              type="button"
              phx-click="select_account"
              phx-value-id={account.id}
              class={[
                "w-full rounded-md border p-3 text-left transition",
                if(@selected_account && @selected_account.id == account.id,
                  do: "border-sr-brand bg-sr-brand/10",
                  else: "border-sr-line bg-sr-surface hover:border-sr-brand/50"
                )
              ]}
            >
              <div class="flex items-center justify-between gap-2">
                <span class="font-medium text-sr-ink">{account.name}</span>
                <span class="rounded border border-sr-line px-1.5 py-0.5 font-mono text-xs text-sr-muted">
                  {account.scope_kind}: {account.scope_ref}
                </span>
              </div>
              <div class="mt-1 text-xs text-sr-muted">
                {account.customer_name} &middot; Commit {Decimal.to_string(account.commitment_kw)} kW &middot; {account.currency} {Decimal.to_string(
                  account.kwh_rate
                )}/kWh
              </div>
            </button>
          <% end %>
        </div>
      <% end %>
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
      id="power-periods-panel"
      class="rounded-lg border border-sr-line bg-sr-surface p-4"
    >
      <div class="flex flex-wrap items-center justify-between gap-2">
        <h2 class="text-sm font-semibold uppercase tracking-wide text-sr-muted">
          12-Period Power Statement History
          <%= if @selected_account do %>
            &middot; <span class="text-sr-ink">{@selected_account.name}</span>
          <% end %>
        </h2>
        <%= if @comparison do %>
          <div class="flex flex-wrap items-center gap-3 text-xs text-sr-muted">
            <span>
              Cumulative Energy:
              <strong class="text-sr-ink">{Decimal.to_string(@comparison.total_kwh)} kWh</strong>
            </span>
            <span>
              Peak Demand:
              <strong class="text-sr-ink">{Decimal.to_string(@comparison.max_peak_kw)} kW</strong>
            </span>
          </div>
        <% end %>
      </div>

      <%= if @periods == [] do %>
        <p class="mt-3 text-sm text-sr-muted">
          No finalized power billing periods recorded for this account yet.
        </p>
      <% else %>
        <div class="mt-3 overflow-x-auto">
          <table class="w-full text-left text-sm">
            <thead class="border-b border-sr-line text-xs uppercase text-sr-muted">
              <tr>
                <th class="py-2 pr-3">Period</th>
                <th class="py-2 pr-3">Total kWh</th>
                <th class="py-2 pr-3">Peak kW</th>
                <th class="py-2 pr-3">Avg kW</th>
                <th class="py-2 pr-3">Overage kW</th>
                <th class="py-2 pr-3">Imbalance</th>
                <th class="py-2 pr-3">Buckets</th>
                <th class="py-2 text-right">Statement</th>
              </tr>
            </thead>
            <tbody class="divide-y divide-sr-line">
              <%= for period <- @periods do %>
                <tr id={"power-period-#{period.id}"}>
                  <td class="py-2 pr-3 font-mono text-xs text-sr-ink">
                    {Date.to_iso8601(DateTime.to_date(period.period_start))}
                  </td>
                  <td class="py-2 pr-3 font-medium text-sr-ink">
                    {Decimal.to_string(period.total_kwh)} kWh
                  </td>
                  <td class="py-2 pr-3 font-mono text-xs text-sr-ink">
                    {Decimal.to_string(period.peak_kw)} kW
                  </td>
                  <td class="py-2 pr-3 font-mono text-xs text-sr-muted">
                    {Decimal.to_string(period.avg_kw)} kW
                  </td>
                  <td class="py-2 pr-3">
                    <%= if Decimal.gt?(period.overage_kw, 0) do %>
                      <span class="rounded bg-red-500/15 px-2 py-0.5 text-xs font-medium text-red-600">
                        +{Decimal.to_string(period.overage_kw)} kW
                      </span>
                    <% else %>
                      <span class="rounded bg-emerald-500/15 px-2 py-0.5 text-xs font-medium text-emerald-600">
                        Within {Decimal.to_string(period.commitment_kw)} kW
                      </span>
                    <% end %>
                  </td>
                  <td class="py-2 pr-3 font-mono text-xs text-sr-muted">
                    {Decimal.to_string(period.phase_imbalance_pct)}%
                  </td>
                  <td class="py-2 pr-3 font-mono text-xs text-sr-muted">
                    {period.observed_bucket_count}/{period.expected_bucket_count}
                  </td>
                  <td class="py-2 text-right">
                    <%= if period.status == "closed" do %>
                      <div class="inline-flex items-center gap-2">
                        <a
                          href={"/api/v1/power/billing-periods/#{period.id}/statement.pdf"}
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

  attr :period, :map, required: true
  attr :form, :any, required: true

  def email_modal(assigns) do
    ~H"""
    <div
      id="power-email-statement-modal"
      class="fixed inset-0 z-50 flex items-center justify-center bg-black/50 p-4"
    >
      <div class="w-full max-w-lg rounded-lg border border-sr-line bg-sr-surface p-6 shadow-xl">
        <h3 class="text-lg font-semibold text-sr-ink">Email Power PDF Usage Statement</h3>
        <p class="mt-1 font-mono text-xs text-sr-muted">
          Period: {Date.to_iso8601(DateTime.to_date(@period.period_start))} &middot; SHA-256: {String.slice(
            @period.statement_sha256 || "",
            0,
            16
          )}...
        </p>
        <.form
          for={@form}
          id="power-email-statement-form"
          phx-submit="send_statement_email"
          class="mt-4 space-y-4"
        >
          <.input
            field={@form[:recipients]}
            type="text"
            label="Recipients (comma-separated)"
            placeholder="facilities@example.net, billing@example.net"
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
