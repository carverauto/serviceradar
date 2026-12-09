defmodule ServiceRadarWebNGWeb.LogLive.NetflowSummaryPanel do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  import ServiceRadarWebNGWeb.LogLive.Index.ActivityCards, only: [netflow_activity_cards: 1]

  alias ServiceRadarWebNGWeb.LogLive.Index, as: Panel
  alias ServiceRadarWebNGWeb.LogLive.NetflowSummaryOverview
  alias ServiceRadarWebNGWeb.LogLive.NetflowSummaryTalkers
  alias ServiceRadarWebNGWeb.LogLive.NetflowSummaryTopology
  alias ServiceRadarWebNGWeb.LogLive.NetflowSummaryTraffic

  attr(:summary, :map, required: true)
  attr(:top_talkers, :list, default: [])
  attr(:top_ports, :list, default: [])
  attr(:rdns_map, :map, default: %{})
  attr(:timeseries, :map, required: true)
  attr(:timeseries_compare, :map, default: %{bucket_seconds: 300, points: []})
  attr(:timeseries_stacked, :map, default: %{bucket_seconds: 300, points: []})
  attr(:protocol_activity, :map, default: %{bucket_seconds: 300, keys: [], points: [], colors: %{}})
  attr(:app_activity, :map, default: %{bucket_seconds: 300, keys: [], points: [], colors: %{}})
  attr(:frequent_talkers_packets, :list, default: [])
  attr(:frequent_talkers_bytes, :list, default: [])
  attr(:compare_mode, :string, default: "off")
  attr(:geo_heatmap, :list, default: [])
  attr(:geo_side, :string, default: "dst")
  attr(:sankey_prefix, :integer, default: 24)
  attr(:sankey, :map, default: %{edges: [], sources: [], mids: [], dests: []})
  attr(:netflow_sankey_edges_json, :string, default: "[]")
  attr(:stack_mode, :string, default: "ports")
  attr(:graph_mode, :string, default: "stacked")
  attr(:base_path, :string, required: true)
  attr(:query, :string, required: true)
  attr(:limit, :integer, required: true)
  attr(:compact?, :boolean, default: false)
  attr(:talker_cidr, :integer, default: nil)
  attr(:view, :string, default: "overview")
  attr(:timezone, :string, required: true)

  def netflow_summary(assigns) do
    # Sometimes called with a hand-built assigns map. Fill the keys that the
    # panel reads so a missing sankey payload cannot crash the render.
    assigns =
      assigns
      |> assign_new(:netflow_sankey_edges_json, fn -> "[]" end)
      |> assign_new(:sankey_prefix, fn -> 24 end)
      |> assign_new(:stack_mode, fn -> Panel.default_netflow_stack_mode() end)

    assigns =
      assign(
        assigns,
        :patch_opts,
        Panel.netflow_patch_opts(
          Map.get(assigns, :compact?, false),
          Map.get(assigns, :talker_cidr),
          Map.get(assigns, :compare_mode),
          Map.get(assigns, :geo_side),
          Map.get(assigns, :sankey_prefix),
          Map.get(assigns, :stack_mode),
          Map.get(assigns, :graph_mode),
          Map.get(assigns, :view, "overview")
        )
      )

    summary = assigns.summary

    assigns =
      assigns
      |> assign(:total, Map.get(summary, :total, 0))
      |> assign(:tcp, Map.get(summary, :tcp, 0))
      |> assign(:udp, Map.get(summary, :udp, 0))
      |> assign(:other, Map.get(summary, :other, 0))
      |> assign(:total_bytes, Map.get(summary, :total_bytes, 0))

    ~H"""
    <div class="space-y-3">
      {NetflowSummaryTraffic.controls(assigns)}
      <.netflow_activity_cards
        :if={@view == "traffic"}
        timezone={@timezone}
        timeseries={@timeseries}
        protocol_activity={@protocol_activity}
        app_activity={@app_activity}
        graph_mode={@graph_mode}
      />
      {NetflowSummaryTalkers.icicle(assigns)}
      {NetflowSummaryTraffic.compare(assigns)}
      {NetflowSummaryTopology.panel(assigns)}
      {NetflowSummaryOverview.panel(assigns)}
      {NetflowSummaryTalkers.lists(assigns)}
      <.ui_panel :if={@view == "explorer"} class="p-4">
        <div class="text-sm font-medium">Flow Explorer</div>
        <div class="text-xs text-sr-muted mt-1">
          Detailed flow rows are shown below in the table. Use SRQL and presets to refine the dataset.
        </div>
      </.ui_panel>
    </div>
    """
  end
end
