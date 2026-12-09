defmodule ServiceRadarWebNGWeb.LogLive.Index.ActivityCards do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  import ServiceRadarWebNGWeb.LogLive.Index.TrafficLabels, only: [format_bucket: 1]

  alias ServiceRadarWebNGWeb.Netflow.RangeSelection

  @default_stack_mode "ports"

  attr(:id, :string, required: true)
  attr(:points, :list, default: [])
  attr(:keys, :list, default: [])
  attr(:mode, :string, default: @default_stack_mode)
  attr(:series_field, :string, default: nil)
  attr(:colors, :map, default: %{})
  attr(:range_intervals, :list, default: [])
  attr(:range_event, :string, default: nil)
  attr(:range_accessible_name, :string, default: "Select a NetFlow Traffic Over Time range")
  attr(:range_bucket_name, :string, default: "traffic")
  attr(:timezone, :string, required: true)

  def netflow_timeseries_stacked_area_chart(assigns) do
    points = Enum.filter(assigns.points, &is_map/1)

    assigns =
      assigns
      |> assign(:points, points)
      |> assign(:keys, Enum.filter(assigns.keys || [], &is_binary/1))

    ~H"""
    <div :if={@points == [] or @keys == []} class="py-6 text-center text-sm text-sr-muted">
      No {@mode} samples in this window.
    </div>

    <div :if={@points != [] and @keys != []} class="w-full">
      <div
        id={@id}
        class={["w-full h-56", @range_event && "touch-pan-y"]}
        phx-hook="NetflowStackedAreaChart"
        phx-update="ignore"
        data-timezone={@timezone}
        data-keys={Jason.encode!(@keys)}
        data-points={Jason.encode!(@points)}
        data-series-field={@series_field || ""}
        data-colors={Jason.encode!(@colors || %{})}
        data-range-intervals={@range_event && Jason.encode!(@range_intervals)}
        data-range-event={@range_event}
        role={@range_event && "group"}
        tabindex={@range_event && "0"}
        aria-label={@range_event && @range_accessible_name}
        aria-describedby={@range_event && "#{@id}-range-instructions"}
      >
        <svg class="w-full h-full" role="img" aria-label={"NetFlow #{@mode} over time"}></svg>
        <p :if={@range_event} id={"#{@id}-range-instructions"} class="sr-only">
          Use Left and Right Arrow to move through {@range_bucket_name} buckets. Hold Shift to
          extend a range, press Enter to apply it, or Escape to clear it.
        </p>
        <p :if={@range_event} data-range-status aria-live="polite" class="sr-only"></p>
      </div>
    </div>
    """
  end

  attr(:timeseries, :map, required: true)
  attr(:protocol_activity, :map, required: true)
  attr(:app_activity, :map, required: true)
  attr(:graph_mode, :string, required: true)
  attr(:timezone, :string, required: true)

  def netflow_activity_cards(assigns) do
    ~H"""
    <div class="grid grid-cols-1 gap-3 lg:grid-cols-2">
      <.ui_panel class="p-0" body_class="p-0">
        <div class="p-3 border-b border-sr-line bg-sr-subtle/30 flex items-center justify-between">
          <div class="text-xs uppercase tracking-wider text-sr-muted">
            Activity By Protocol
          </div>
          <div class="text-xs text-sr-muted font-mono">
            bucket: {format_bucket(
              Map.get(@protocol_activity, :bucket_seconds, @timeseries.bucket_seconds)
            )}
          </div>
        </div>
        <div class="p-3">
          <.netflow_timeseries_stacked_area_chart
            id="netflow-protocol-stacked"
            timezone={@timezone}
            points={Map.get(@protocol_activity, :points, [])}
            keys={Map.get(@protocol_activity, :keys, [])}
            colors={Map.get(@protocol_activity, :colors, %{})}
            series_field="protocol_group"
            mode="protocols"
            range_intervals={
              if(@graph_mode != "sankey",
                do: RangeSelection.canonical_intervals(@timeseries.points),
                else: []
              )
            }
            range_event={@graph_mode != "sankey" && "netflow_range_selected"}
            range_accessible_name="Select an Activity by Protocol time range"
            range_bucket_name="protocol activity"
          />
        </div>
      </.ui_panel>

      <.ui_panel class="p-0" body_class="p-0">
        <div class="p-3 border-b border-sr-line bg-sr-subtle/30 flex items-center justify-between">
          <div class="text-xs uppercase tracking-wider text-sr-muted">
            Activity By Application
          </div>
          <div class="text-xs text-sr-muted font-mono">
            top: {length(Map.get(@app_activity, :keys, []))}
          </div>
        </div>
        <div class="p-3">
          <.netflow_timeseries_stacked_area_chart
            id="netflow-app-stacked"
            timezone={@timezone}
            points={Map.get(@app_activity, :points, [])}
            keys={Map.get(@app_activity, :keys, [])}
            colors={Map.get(@app_activity, :colors, %{})}
            series_field="app"
            mode="apps"
            range_intervals={
              if(@graph_mode != "sankey",
                do: RangeSelection.canonical_intervals(@timeseries.points),
                else: []
              )
            }
            range_event={@graph_mode != "sankey" && "netflow_range_selected"}
            range_accessible_name="Select an Activity by Application time range"
            range_bucket_name="application activity"
          />
        </div>
      </.ui_panel>
    </div>
    """
  end
end
