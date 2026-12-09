defmodule ServiceRadarWebNGWeb.LogLive.NetflowSummaryTopology do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  import ServiceRadarWebNGWeb.LogLive.Index.TrafficLabels, only: [format_netflow_bytes: 1]

  alias ServiceRadarWebNGWeb.LogLive.Index, as: Panel

  def panel(assigns) do
    ~H"""
    <.ui_panel :if={@view == "topology"} class="p-3">
      <div class="flex flex-col gap-4 lg:flex-row lg:items-start lg:justify-between">
        <div>
          <div class="text-xs uppercase tracking-wider text-sr-muted">Geo</div>
          <div class="mt-2 flex flex-wrap items-center gap-2">
            <.ui_button
              size="xs"
              variant="ghost"
              active={@geo_side == "dst"}
              class="rounded-full"
              patch={
                Panel.netflow_talker_cidr_patch(
                  @base_path,
                  @query,
                  @limit,
                  Map.put(@patch_opts, :geo_side, "dst")
                )
              }
            >
              Destination
            </.ui_button>
            <.ui_button
              size="xs"
              variant="ghost"
              active={@geo_side == "src"}
              class="rounded-full"
              patch={
                Panel.netflow_talker_cidr_patch(
                  @base_path,
                  @query,
                  @limit,
                  Map.put(@patch_opts, :geo_side, "src")
                )
              }
            >
              Source
            </.ui_button>
          </div>
        </div>

        <div>
          <div class="text-xs uppercase tracking-wider text-sr-muted">Sankey</div>
          <div class="mt-2 flex flex-wrap items-center gap-2">
            <.ui_button
              size="xs"
              variant="ghost"
              active={@sankey_prefix == 24}
              class="rounded-full"
              patch={
                Panel.netflow_talker_cidr_patch(
                  @base_path,
                  @query,
                  @limit,
                  Map.put(@patch_opts, :sankey_prefix, 24)
                )
              }
            >
              /24
            </.ui_button>
            <.ui_button
              size="xs"
              variant="ghost"
              active={@sankey_prefix == 16}
              class="rounded-full"
              patch={
                Panel.netflow_talker_cidr_patch(
                  @base_path,
                  @query,
                  @limit,
                  Map.put(@patch_opts, :sankey_prefix, 16)
                )
              }
            >
              /16
            </.ui_button>
            <.ui_button
              size="xs"
              variant="ghost"
              class="rounded-full"
              patch={
                Panel.netflow_talker_cidr_patch(
                  @base_path,
                  @query
                  |> Panel.strip_filter("src_cidr")
                  |> Panel.strip_filter("dst_cidr")
                  |> Panel.strip_filter("dst_port"),
                  @limit,
                  @patch_opts
                )
              }
            >
              Reset Edge Filter
            </.ui_button>
            <.ui_button
              size="xs"
              variant="ghost"
              class="rounded-full"
              patch={
                Panel.netflow_talker_cidr_patch(
                  @base_path,
                  @query
                  |> Panel.strip_filter("src_cidr")
                  |> Panel.strip_filter("dst_cidr")
                  |> Panel.strip_filter("dst_port")
                  |> Panel.strip_filter("src_country_iso2")
                  |> Panel.strip_filter("dst_country_iso2"),
                  @limit,
                  @patch_opts
                )
              }
            >
              Reset Topology
            </.ui_button>
          </div>
        </div>
      </div>
    </.ui_panel>

    <div
      :if={@view == "topology"}
      class="grid grid-cols-1 gap-3 lg:grid-cols-3"
    >
      <.ui_panel class="p-3 lg:col-span-2">
        <div class="flex items-center justify-between">
          <div class="text-xs uppercase tracking-wider text-sr-muted">
            Traffic Sankey (Top 40 Edges)
          </div>
          <div class="text-[10px] font-mono text-sr-muted">
            src:/{@sankey_prefix} -> port -> dst:/{@sankey_prefix}
          </div>
        </div>
        <div class="mt-3">
          <div
            id={"netflow-sankey-#{@sankey_prefix}"}
            phx-hook="NetflowSankeyChart"
            data-edges={@netflow_sankey_edges_json || "[]"}
            class="w-full"
          >
            <svg class="w-full h-[34rem]"></svg>
            <div
              :if={Map.get(@sankey, :edges, []) == []}
              class="py-8 text-center text-sm text-sr-muted"
            >
              No Sankey edges in this window.
            </div>
          </div>
        </div>
      </.ui_panel>

      <.ui_panel class="p-3">
        <div class="flex items-center justify-between">
          <div class="text-xs uppercase tracking-wider text-sr-muted">
            Geo Heatmap (Top Countries)
          </div>
          <div class="text-[10px] font-mono text-sr-muted">
            {@geo_side}
          </div>
        </div>
        <div class="mt-3">
          <.netflow_geo_heatmap rows={@geo_heatmap} />
        </div>
      </.ui_panel>
    </div>
    """
  end

  attr(:rows, :list, default: [])

  def netflow_geo_heatmap(assigns) do
    rows =
      assigns.rows
      |> Enum.filter(&is_map/1)
      |> Enum.take(48)

    max_bytes =
      rows
      |> Enum.map(&Map.get(&1, :bytes, 0))
      |> Enum.max(fn -> 0 end)

    assigns =
      assigns
      |> assign(:rows, rows)
      |> assign(:max_bytes, max_bytes)

    ~H"""
    <div :if={@rows == []} class="py-6 text-center text-sm text-sr-muted">
      No GeoIP samples in this window.
    </div>

    <div :if={@rows != []} class="grid grid-cols-4 sm:grid-cols-6 gap-2">
      <%= for row <- @rows do %>
        {alpha = netflow_heat_alpha(Map.get(row, :bytes, 0), @max_bytes)}
        <button
          type="button"
          phx-click="netflow_geo_click"
          phx-value-country={Map.get(row, :country)}
          class="rounded-lg border border-sr-line p-2 text-left hover:border-sr-brand/50 transition-colors"
          style={"background-color: rgba(59, 130, 246, #{alpha})"}
        >
          <div class="text-xs font-mono">{Map.get(row, :country)}</div>
          <div class="text-[10px] text-sr-muted font-mono">
            {format_netflow_bytes(Map.get(row, :bytes))}
          </div>
        </button>
      <% end %>
    </div>
    """
  end

  def netflow_heat_alpha(bytes, max_bytes) when is_integer(bytes) and is_integer(max_bytes) and max_bytes > 0 do
    ratio = bytes / max_bytes
    Float.round(0.08 + min(max(ratio, 0.0), 1.0) * 0.65, 3)
  end

  def netflow_heat_alpha(_bytes, _max_bytes), do: 0.08
end
