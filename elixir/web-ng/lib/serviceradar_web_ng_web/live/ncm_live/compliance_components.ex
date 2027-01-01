defmodule ServiceRadarWebNGWeb.NcmLive.ComplianceComponents do
  @moduledoc """
  View components for NCM compliance policy packs and recent verdicts.
  """

  use Phoenix.Component

  import ServiceRadarWebNGWeb.UIComponents, only: [ui_table_class: 1]

  attr :compliance_packs, :list, required: true
  attr :compliance_results, :list, required: true

  def compliance_panel(assigns) do
    ~H"""
    <div class="grid gap-4 lg:grid-cols-2">
      <div class="rounded-sr-panel border border-sr-line bg-sr-surface p-4">
        <h2 class="mb-3 text-sm font-semibold text-sr-ink">Policy Packs</h2>
        <div class="space-y-2">
          <%= for p <- @compliance_packs do %>
            <div class="rounded-sr-control border border-sr-line bg-sr-canvas p-3">
              <div class="font-medium text-sr-ink">{p.name}</div>
              <p class="text-xs text-sr-muted">{p.description}</p>
            </div>
          <% end %>
        </div>
      </div>
      <div class="rounded-sr-panel border border-sr-line bg-sr-surface p-4">
        <h2 class="mb-3 text-sm font-semibold text-sr-ink">Recent Verdicts</h2>
        <table class={ui_table_class(size: "sm", class: "w-full")}>
          <thead>
            <tr>
              <th>Device</th>
              <th>Pack</th>
              <th>Status</th>
              <th>Pass / Fail</th>
            </tr>
          </thead>
          <tbody>
            <%= for r <- @compliance_results do %>
              <tr>
                <td class="font-mono text-xs">{r.device_uid}</td>
                <td>{r.pack_name}</td>
                <td>{r.status}</td>
                <td>{r.passed_count} / {r.failed_count}</td>
              </tr>
            <% end %>
          </tbody>
        </table>
      </div>
    </div>
    """
  end
end
