defmodule ServiceRadarWebNGWeb.LogLive.NetflowSummaryTraffic do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  import ServiceRadarWebNGWeb.LogLive.Index.ActivityCards,
    only: [netflow_timeseries_stacked_area_chart: 1]

  import ServiceRadarWebNGWeb.LogLive.Index.TimeseriesChart, only: [netflow_timeseries_chart: 1]
  import ServiceRadarWebNGWeb.LogLive.Index.TrafficLabels, only: [format_bucket: 1]

  alias ServiceRadarWebNGWeb.LogLive.Index, as: Panel
  alias ServiceRadarWebNGWeb.Netflow.RangeSelection

  def controls(assigns) do
    ~H"""
    <.ui_panel class="p-3">
      <div class="grid grid-cols-1 gap-3 md:grid-cols-2 xl:grid-cols-4">
        <.link
          patch={
            Panel.netflow_talker_cidr_patch(
              @base_path,
              @query,
              @limit,
              Map.put(@patch_opts, :view, "traffic")
            )
          }
          class={[
            "rounded-xl border bg-sr-surface p-3 transition hover:border-sr-brand/40 hover:bg-sr-subtle/30",
            @view == "traffic" && "border-sr-brand/50 bg-sr-brand/5",
            @view != "traffic" && "border-sr-line"
          ]}
        >
          <div class="text-sm font-semibold">Traffic Analysis</div>
          <div class="mt-1 text-xs text-sr-muted">
            Rate trends, protocol/app activity, stacked series
          </div>
        </.link>
        <.link
          patch={
            Panel.netflow_talker_cidr_patch(
              @base_path,
              @query,
              @limit,
              Map.put(@patch_opts, :view, "talkers")
            )
          }
          class={[
            "rounded-xl border bg-sr-surface p-3 transition hover:border-sr-brand/40 hover:bg-sr-subtle/30",
            @view == "talkers" && "border-sr-brand/50 bg-sr-brand/5",
            @view != "talkers" && "border-sr-line"
          ]}
        >
          <div class="text-sm font-semibold">Talkers & Ports</div>
          <div class="mt-1 text-xs text-sr-muted">
            Heavy hitters, frequent talkers, top destinations
          </div>
        </.link>
        <.link
          patch={
            Panel.netflow_talker_cidr_patch(
              @base_path,
              @query,
              @limit,
              Map.put(@patch_opts, :view, "topology")
            )
          }
          class={[
            "rounded-xl border bg-sr-surface p-3 transition hover:border-sr-brand/40 hover:bg-sr-subtle/30",
            @view == "topology" && "border-sr-brand/50 bg-sr-brand/5",
            @view != "topology" && "border-sr-line"
          ]}
        >
          <div class="text-sm font-semibold">Topology</div>
          <div class="mt-1 text-xs text-sr-muted">Sankey flow path and geo distribution</div>
        </.link>
        <.link
          patch={
            Panel.netflow_talker_cidr_patch(
              @base_path,
              @query,
              @limit,
              Map.put(@patch_opts, :view, "explorer")
            )
          }
          class={[
            "rounded-xl border bg-sr-surface p-3 transition hover:border-sr-brand/40 hover:bg-sr-subtle/30",
            @view == "explorer" && "border-sr-brand/50 bg-sr-brand/5",
            @view != "explorer" && "border-sr-line"
          ]}
        >
          <div class="text-sm font-semibold">Flow Explorer</div>
          <div class="mt-1 text-xs text-sr-muted">
            Raw records table with SRQL-driven filtering
          </div>
        </.link>
      </div>
    </.ui_panel>

    <.ui_panel :if={@view in ["overview", "traffic"]} class="p-0" body_class="p-0">
      <div class="p-3 border-b border-sr-line bg-sr-subtle/30 flex items-center justify-between">
        <div class="text-xs uppercase tracking-wider text-sr-muted">Traffic Over Time</div>
        <div class="flex flex-wrap items-center gap-1">
          <.ui_button
            size="xs"
            variant="ghost"
            active={@graph_mode == "lines"}
            class="rounded-full"
            patch={
              Panel.netflow_talker_cidr_patch(
                @base_path,
                @query,
                @limit,
                Map.put(@patch_opts, :graph_mode, "lines")
              )
            }
          >
            Lines
          </.ui_button>
          <.ui_button
            size="xs"
            variant="ghost"
            active={@graph_mode == "grid"}
            class="rounded-full"
            patch={
              Panel.netflow_talker_cidr_patch(
                @base_path,
                @query,
                @limit,
                Map.put(@patch_opts, :graph_mode, "grid")
              )
            }
          >
            Grid
          </.ui_button>
          <.ui_button
            size="xs"
            variant="ghost"
            active={@graph_mode == "stacked"}
            class="rounded-full"
            patch={
              Panel.netflow_talker_cidr_patch(
                @base_path,
                @query,
                @limit,
                Map.put(@patch_opts, :graph_mode, "stacked")
              )
            }
          >
            Stacked
          </.ui_button>
          <.ui_button
            size="xs"
            variant="ghost"
            active={@graph_mode == "stacked100"}
            class="rounded-full"
            patch={
              Panel.netflow_talker_cidr_patch(
                @base_path,
                @query,
                @limit,
                Map.put(@patch_opts, :graph_mode, "stacked100")
              )
            }
          >
            100%
          </.ui_button>
          <.ui_button
            size="xs"
            variant="ghost"
            active={@graph_mode == "sankey"}
            class="rounded-full"
            patch={
              Panel.netflow_talker_cidr_patch(
                @base_path,
                @query,
                @limit,
                @patch_opts
                |> Map.put(:graph_mode, "sankey")
                |> Map.put(:view, "topology")
              )
            }
          >
            Sankey
          </.ui_button>
          <span class="text-xs text-sr-muted font-mono">
            bucket: {format_bucket(@timeseries.bucket_seconds)}
          </span>
        </div>
      </div>
      <div class="p-3">
        <%= if @graph_mode in ["stacked", "stacked100"] do %>
          <div class="flex flex-wrap items-center justify-between gap-2 mb-2">
            <div class="text-xs uppercase tracking-wider text-sr-muted">Series</div>
            <div class="flex flex-wrap items-center gap-1">
              <.ui_button
                size="xs"
                variant="ghost"
                active={@stack_mode == "ports"}
                class="rounded-full"
                patch={
                  Panel.netflow_talker_cidr_patch(
                    @base_path,
                    @query,
                    @limit,
                    Map.put(@patch_opts, :stack_mode, "ports")
                  )
                }
              >
                Ports
              </.ui_button>
              <.ui_button
                size="xs"
                variant="ghost"
                active={@stack_mode == "talkers"}
                class="rounded-full"
                patch={
                  Panel.netflow_talker_cidr_patch(
                    @base_path,
                    @query,
                    @limit,
                    Map.put(@patch_opts, :stack_mode, "talkers")
                  )
                }
              >
                Talkers
              </.ui_button>
            </div>
          </div>
          <.netflow_timeseries_stacked_area_chart
            id="netflow-top-stacked"
            timezone={@timezone}
            points={
              if(
                @graph_mode == "stacked100",
                do:
                  Panel.netflow_stacked_percent_points(
                    Map.get(@timeseries_stacked, :points, []),
                    Map.get(@timeseries_stacked, :keys, [])
                  ),
                else: Map.get(@timeseries_stacked, :points, [])
              )
            }
            keys={Map.get(@timeseries_stacked, :keys, [])}
            mode={@stack_mode}
            range_intervals={RangeSelection.canonical_intervals(@timeseries.points)}
            range_event="netflow_range_selected"
          />
        <% else %>
          <.netflow_timeseries_chart
            timezone={@timezone}
            points={@timeseries.points}
            compare_points={Map.get(@timeseries_compare, :points, [])}
            bucket_seconds={@timeseries.bucket_seconds}
            compare_mode={@compare_mode}
            mode={@graph_mode}
          />
        <% end %>
      </div>
    </.ui_panel>
    """
  end

  def compare(assigns) do
    ~H"""
    <.ui_panel :if={@view == "traffic" and @graph_mode in ["lines", "grid"]} class="p-3">
      <div>
        <div class="text-xs uppercase tracking-wider text-sr-muted">Compare</div>
        <div class="mt-2 flex flex-wrap items-center gap-2">
          <.ui_button
            size="xs"
            variant="ghost"
            active={@compare_mode == "off"}
            class="rounded-full"
            patch={
              Panel.netflow_talker_cidr_patch(
                @base_path,
                @query,
                @limit,
                Map.put(@patch_opts, :compare_mode, "off")
              )
            }
          >
            Off
          </.ui_button>
          <.ui_button
            size="xs"
            variant="ghost"
            active={@compare_mode == "previous"}
            class="rounded-full"
            patch={
              Panel.netflow_talker_cidr_patch(
                @base_path,
                @query,
                @limit,
                Map.put(@patch_opts, :compare_mode, "previous")
              )
            }
          >
            Previous Window
          </.ui_button>
          <.ui_button
            size="xs"
            variant="ghost"
            active={@compare_mode == "yesterday"}
            class="rounded-full"
            patch={
              Panel.netflow_talker_cidr_patch(
                @base_path,
                @query,
                @limit,
                Map.put(@patch_opts, :compare_mode, "yesterday")
              )
            }
          >
            Yesterday
          </.ui_button>
        </div>
      </div>
    </.ui_panel>
    """
  end
end
