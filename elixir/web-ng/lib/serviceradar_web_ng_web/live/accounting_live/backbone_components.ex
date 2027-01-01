defmodule ServiceRadarWebNGWeb.AccountingLive.BackboneComponents do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.AccountingLive.Charts

  attr :backbone_groups, :list, required: true
  attr :selected_group, :any, required: true
  attr :backbone_series, :any, required: true

  def backbone_panel(assigns) do
    ~H"""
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
          <.backbone_summary_cards backbone_series={@backbone_series} />
          <.backbone_stacked_chart backbone_series={@backbone_series} />
          <.backbone_links_table backbone_series={@backbone_series} />
        <% end %>
      <% end %>
    </section>
    """
  end

  attr :backbone_series, :map, required: true

  defp backbone_summary_cards(assigns) do
    ~H"""
    <div class="grid grid-cols-1 gap-4 md:grid-cols-3 lg:grid-cols-6">
      <div class="rounded-md border border-sr-line p-3">
        <div class="text-xs uppercase text-sr-muted">Combined Now (In / Out)</div>
        <div class="mt-1 text-sm font-semibold text-sr-ink">
          {Charts.format_bps(@backbone_series.combined.now_in_bps)} / {Charts.format_bps(
            @backbone_series.combined.now_out_bps
          )}
        </div>
      </div>
      <div class="rounded-md border border-sr-line p-3">
        <div class="text-xs uppercase text-sr-muted">Combined Avg (In / Out)</div>
        <div class="mt-1 text-sm font-semibold text-sr-ink">
          {Charts.format_bps(@backbone_series.combined.avg_in_bps)} / {Charts.format_bps(
            @backbone_series.combined.avg_out_bps
          )}
        </div>
      </div>
      <div class="rounded-md border border-sr-line p-3">
        <div class="text-xs uppercase text-sr-muted">Combined Max (In / Out)</div>
        <div class="mt-1 text-sm font-semibold text-sr-ink">
          {Charts.format_bps(@backbone_series.combined.max_in_bps)} / {Charts.format_bps(
            @backbone_series.combined.max_out_bps
          )}
        </div>
      </div>
      <div class="rounded-md border border-sr-line p-3">
        <div class="text-xs uppercase text-sr-muted">Combined 95th Billable</div>
        <div class="mt-1 text-sm font-semibold text-sr-ink">
          {Charts.format_bps(@backbone_series.combined.p95_billable_bps)}
        </div>
      </div>
      <div class="rounded-md border border-sr-line p-3">
        <div class="text-xs uppercase text-sr-muted">Combined Total Transfer</div>
        <div class="mt-1 text-sm font-semibold text-sr-ink">
          {Charts.format_bytes(@backbone_series.combined.total_in_bytes)} / {Charts.format_bytes(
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
            {Charts.backbone_utilization_pct(@backbone_series)}%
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
            d={Charts.arc_svg_path(Charts.backbone_utilization_pct(@backbone_series))}
            fill="none"
            stroke="#2563eb"
            stroke-width="8"
            stroke-linecap="round"
          />
        </svg>
      </div>
    </div>
    """
  end

  attr :backbone_series, :map, required: true

  defp backbone_stacked_chart(assigns) do
    ~H"""
    <div
      id="backbone-stacked-chart"
      class="rounded-md border border-sr-line bg-sr-surface-alt/40 p-3"
    >
      <div class="mb-2 flex flex-wrap items-center justify-between gap-2 text-xs text-sr-muted">
        <span class="font-medium">
          Stacked Per-Link Throughput (Inbound above / Outbound below baseline)
        </span>
        <div class="flex flex-wrap items-center gap-3">
          <%= for layer <- Charts.stacked_link_layers(@backbone_series) do %>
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
        <%= for layer <- Charts.stacked_link_layers(@backbone_series) do %>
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
    """
  end

  attr :backbone_series, :map, required: true

  defp backbone_links_table(assigns) do
    ~H"""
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
                {Charts.format_bps(link.now_in_bps)} / {Charts.format_bps(link.now_out_bps)}
              </td>
              <td class="py-2 pr-3">
                {Charts.format_bps(link.avg_in_bps)} / {Charts.format_bps(link.avg_out_bps)}
              </td>
              <td class="py-2 pr-3">
                {Charts.format_bps(link.max_in_bps)} / {Charts.format_bps(link.max_out_bps)}
              </td>
              <td class="py-2 pr-3 font-medium">{Charts.format_bps(link.p95_billable_bps)}</td>
              <td class="py-2">
                {Charts.format_bytes(link.total_in_bytes + link.total_out_bytes)}
              </td>
            </tr>
          <% end %>
        </tbody>
        <tfoot class="border-t-2 border-sr-line font-semibold text-sr-ink">
          <tr id="backbone-combined-row">
            <td class="py-2 pr-3">Combined</td>
            <td class="py-2 pr-3">
              {Charts.format_bps(@backbone_series.combined.now_in_bps)} / {Charts.format_bps(
                @backbone_series.combined.now_out_bps
              )}
            </td>
            <td class="py-2 pr-3">
              {Charts.format_bps(@backbone_series.combined.avg_in_bps)} / {Charts.format_bps(
                @backbone_series.combined.avg_out_bps
              )}
            </td>
            <td class="py-2 pr-3">
              {Charts.format_bps(@backbone_series.combined.max_in_bps)} / {Charts.format_bps(
                @backbone_series.combined.max_out_bps
              )}
            </td>
            <td class="py-2 pr-3">
              {Charts.format_bps(@backbone_series.combined.p95_billable_bps)}
            </td>
            <td class="py-2">
              {Charts.format_bytes(
                @backbone_series.combined.total_in_bytes +
                  @backbone_series.combined.total_out_bytes
              )}
            </td>
          </tr>
        </tfoot>
      </table>
    </div>
    """
  end
end
