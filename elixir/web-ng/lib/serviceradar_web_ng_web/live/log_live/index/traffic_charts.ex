defmodule ServiceRadarWebNGWeb.LogLive.Index.TrafficCharts do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.Netflow.RangeSelection

  @default_stack_mode "ports"

  attr(:points, :list, default: [])
  attr(:compare_points, :list, default: [])
  attr(:bucket_seconds, :integer, required: true)
  attr(:compare_mode, :string, default: "off")
  attr(:mode, :string, default: "grid")
  attr(:timezone, :string, required: true)

  def netflow_timeseries_chart(assigns) do
    points =
      Enum.filter(assigns.points, fn point ->
        is_map(point) and RangeSelection.canonical_intervals([point]) != []
      end)

    compare_points = Enum.filter(assigns.compare_points, &is_map/1)

    max_bytes =
      [points, compare_points]
      |> List.flatten()
      |> Enum.map(&Map.get(&1, :bytes, 0))
      |> Enum.max(fn -> 0 end)

    bucket_seconds = assigns.bucket_seconds

    mode = if assigns.mode == "lines", do: :lines, else: :grid

    range_points =
      points
      |> RangeSelection.intervals(mode, 1000)
      |> Enum.zip_with(points, fn interval, point -> Map.put(interval, :point, point) end)

    {axis_start, axis_middle, axis_end} =
      case points do
        [] ->
          {nil, nil, nil}

        [first_point | _] ->
          middle_point = Enum.at(points, div(length(points), 2)) || first_point
          last_point = List.last(points)

          {
            DateTime.to_iso8601(first_point.bucket_start),
            DateTime.to_iso8601(middle_point.bucket_start),
            DateTime.to_iso8601(last_point.bucket_end)
          }
      end

    assigns =
      assigns
      |> assign(:points, points)
      |> assign(:compare_points, compare_points)
      |> assign(:max_bytes, max_bytes)
      |> assign(:bucket_seconds, bucket_seconds)
      |> assign(:range_points, range_points)
      |> assign(:range_buckets, Enum.map(range_points, &Map.take(&1, [:x, :start, :end])))
      |> assign(:axis_start, axis_start)
      |> assign(:axis_middle, axis_middle)
      |> assign(:axis_end, axis_end)

    ~H"""
    <div :if={@points == []} class="py-8 text-center text-sm text-sr-muted">
      No traffic samples in this window.
    </div>

    <div
      :if={@points != []}
      id="netflow-traffic-timeseries"
      phx-hook="NetflowTrafficTooltip"
      data-timezone={@timezone}
      data-points={netflow_timeseries_tooltip_points_json(@range_points, @bucket_seconds)}
      data-bucket-seconds={@bucket_seconds}
      data-range-buckets={Jason.encode!(@range_buckets)}
      data-range-event="netflow_range_selected"
      data-chart-width="1000"
      data-chart-height="160"
      role="group"
      tabindex="0"
      aria-label="Select a Traffic Over Time range"
      aria-describedby="netflow-traffic-range-instructions"
      class="w-full relative touch-pan-y focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-sr-brand/70"
    >
      <p id="netflow-traffic-range-instructions" class="sr-only">
        Use Left and Right Arrow to move through traffic buckets. Hold Shift to extend a range,
        press Enter to apply it, or Escape to clear it.
      </p>
      <svg
        viewBox="0 0 1000 160"
        class="w-full h-40"
        preserveAspectRatio="none"
        role="img"
        aria-label="NetFlow traffic over time"
        data-range-svg
      >
        <defs>
          <linearGradient id="netflowArea" x1="0" y1="0" x2="0" y2="1">
            <stop offset="0%" stop-color="currentColor" stop-opacity="0.20" />
            <stop offset="100%" stop-color="currentColor" stop-opacity="0.02" />
          </linearGradient>
        </defs>

        <%= for y <- [20, 50, 80, 110, 140] do %>
          <line
            x1="0"
            y1={y}
            x2="1000"
            y2={y}
            class="stroke-sr-line"
            stroke-width="1"
          />
        <% end %>

        <%= for x <- [0, 200, 400, 600, 800, 1000] do %>
          <line
            x1={x}
            y1="10"
            x2={x}
            y2="150"
            class="stroke-sr-line/60"
            stroke-width="1"
          />
        <% end %>

        <rect
          data-range-surface
          x="0"
          y="10"
          width="1000"
          height="140"
          fill="transparent"
          pointer-events="all"
        />

        <rect
          data-range-overlay
          y="10"
          height="140"
          class="hidden fill-sr-brand/15 stroke-sr-brand/70"
          stroke-width="1"
          pointer-events="none"
        />

        <text x="4" y="16" class="fill-sr-muted text-[10px] font-mono">
          {format_netflow_bytes(@max_bytes)}
        </text>
        <text x="4" y="82" class="fill-sr-muted text-[10px] font-mono">
          {format_netflow_bytes(trunc(@max_bytes / 2))}
        </text>
        <text x="4" y="150" class="fill-sr-muted text-[10px] font-mono">0 B</text>
        <text
          x="0"
          y="158"
          class="fill-sr-muted text-[10px] font-mono"
          data-netflow-time="axis"
          data-time-iso={@axis_start}
          data-time-fallback={@axis_start}
        >
          {@axis_start}
        </text>
        <text
          x="500"
          y="158"
          text-anchor="middle"
          class="fill-sr-muted text-[10px] font-mono"
          data-netflow-time="axis"
          data-time-iso={@axis_middle}
          data-time-fallback={@axis_middle}
        >
          {@axis_middle}
        </text>
        <text
          x="1000"
          y="158"
          text-anchor="end"
          class="fill-sr-muted text-[10px] font-mono"
          data-netflow-time="axis"
          data-time-iso={@axis_end}
          data-time-fallback={@axis_end}
        >
          {@axis_end}
        </text>

        <%= if @mode != "lines" do %>
          <%= for %{point: point, x: center_x, start: start_time, end: end_time} <- @range_points do %>
            {w = netflow_chart_bar_w(length(@points), 1000)}
            {x = center_x - w / 2}
            {h = netflow_chart_h(Map.get(point, :bytes, 0), @max_bytes, 140)}
            <% title = netflow_bucket_hover_title(point, @bucket_seconds, end_time) %>
            <rect
              x={x}
              y={150 - h}
              width={w}
              height={h}
              class="fill-sr-brand/20 hover:fill-sr-brand/35 transition-colors cursor-pointer"
              phx-click="netflow_bucket"
              phx-value-start={start_time}
              phx-value-end={end_time}
            >
              <title
                data-netflow-time="range-title"
                data-time-start={start_time}
                data-time-end={end_time}
                data-time-fallback={title}
              >
                {title}
              </title>
            </rect>
          <% end %>
        <% end %>

        <polyline
          points={netflow_timeseries_polyline(@points, @max_bytes, 1000, 140, @mode)}
          fill="none"
          class="stroke-sr-brand opacity-80"
          stroke-width="2"
        />

        <polyline
          :if={@compare_points != [] and @compare_mode in ["previous", "yesterday"]}
          points={netflow_timeseries_polyline(@compare_points, @max_bytes, 1000, 140, @mode)}
          fill="none"
          class="stroke-sr-muted/50"
          stroke-dasharray="4 4"
          stroke-width="2"
        />

        <%= for %{point: point, x: cx, start: start_time, end: end_time} <- @range_points do %>
          {cy = 150 - netflow_chart_h(Map.get(point, :bytes, 0), @max_bytes, 140)}
          <% title = netflow_bucket_hover_title(point, @bucket_seconds, end_time) %>
          <circle
            cx={cx}
            cy={cy}
            r="2.6"
            class="fill-sr-brand/80 stroke-sr-surface cursor-pointer"
            stroke-width="1"
            phx-click="netflow_bucket"
            phx-value-start={start_time}
            phx-value-end={end_time}
          >
            <title
              data-netflow-time="range-title"
              data-time-start={start_time}
              data-time-end={end_time}
              data-time-fallback={title}
            >
              {title}
            </title>
          </circle>
        <% end %>
      </svg>

      <p data-range-status aria-live="polite" class="sr-only"></p>

      <div class="mt-2 flex items-center justify-between text-[10px] text-sr-muted font-mono">
        <div>
          <.user_time
            id="netflow-chart-window-start"
            value={@axis_start}
            timezone={@timezone}
            style={:compact}
            fallback={@axis_start}
          />
        </div>
        <div :if={@compare_points != [] and @compare_mode in ["previous", "yesterday"]}>
          compare: {@compare_mode}
        </div>
        <div>
          max: {format_netflow_bytes(@max_bytes)}
        </div>
        <div>
          <.user_time
            id="netflow-chart-window-end"
            value={@axis_end}
            timezone={@timezone}
            style={:compact}
            fallback={@axis_end}
          />
        </div>
      </div>
    </div>
    """
  end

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

  defp netflow_bucket_hover_title(point, bucket_seconds, canonical_end) when is_map(point) do
    bytes = to_int(Map.get(point, :bytes, 0))
    start_dt = Map.get(point, :bucket_start)
    bucket = if is_integer(bucket_seconds) and bucket_seconds > 0, do: bucket_seconds, else: 1
    avg_bps = bytes * 8.0 / bucket

    start_label =
      case start_dt do
        %DateTime{} = dt -> DateTime.to_iso8601(dt)
        _ -> "unknown"
      end

    end_label = if is_binary(canonical_end), do: canonical_end, else: "unknown"

    "window: #{start_label} → #{end_label}\nbytes: #{format_netflow_bytes(bytes)}\navg rate: #{format_netflow_bps(avg_bps)}"
  end

  defp netflow_timeseries_tooltip_points_json(points, bucket_seconds)
       when is_list(points) and is_integer(bucket_seconds) do
    points
    |> Enum.filter(&is_map/1)
    |> Enum.map(fn %{point: point, start: start_time, end: end_time} ->
      %{
        "start" => start_time,
        "end" => end_time,
        "bytes" => to_int(Map.get(point, :bytes, 0)),
        "bucket_seconds" => bucket_seconds
      }
    end)
    |> Jason.encode!()
  rescue
    _ -> "[]"
  end

  defp netflow_timeseries_tooltip_points_json(_points, _bucket_seconds), do: "[]"

  defp netflow_chart_bar_w(total, _width) when total <= 0, do: 1.0
  defp netflow_chart_bar_w(total, width), do: max(width / total, 1.0)

  defp netflow_chart_h(_bytes, 0, _height), do: 1.0

  defp netflow_chart_h(bytes, max_bytes, height) when is_integer(bytes) and is_integer(max_bytes) do
    scaled = bytes / max(max_bytes, 1) * height
    max(scaled, 1.0)
  end

  defp netflow_timeseries_polyline(points, max_bytes, width, height, mode) do
    chart_mode = if mode == "lines", do: :lines, else: :grid

    points
    |> Enum.zip(RangeSelection.x_positions(length(points), chart_mode, width))
    |> Enum.map_join(" ", fn {p, x} ->
      y = 150 - netflow_chart_h(Map.get(p, :bytes, 0), max_bytes, height)
      "#{Float.round(x, 1)},#{Float.round(y, 1)}"
    end)
  end

  def format_bucket(seconds) when is_integer(seconds) and seconds < 60, do: "#{seconds}s"

  def format_bucket(seconds) when is_integer(seconds) and rem(seconds, 3600) == 0, do: "#{div(seconds, 3600)}h"

  def format_bucket(seconds) when is_integer(seconds) and rem(seconds, 60) == 0, do: "#{div(seconds, 60)}m"

  def format_bucket(seconds) when is_integer(seconds), do: "#{seconds}s"

  def format_netflow_bytes(nil), do: "0 B"

  def format_netflow_bytes(bytes) when is_binary(bytes) do
    case Integer.parse(bytes) do
      {value, _} -> format_netflow_bytes(value)
      _ -> "—"
    end
  end

  def format_netflow_bytes(bytes) when is_integer(bytes) and bytes < 1024, do: "#{bytes} B"

  def format_netflow_bytes(bytes) when is_integer(bytes) and bytes < 1_048_576, do: "#{Float.round(bytes / 1024, 1)} KB"

  def format_netflow_bytes(bytes) when is_integer(bytes) and bytes < 1_073_741_824,
    do: "#{Float.round(bytes / 1_048_576, 1)} MB"

  def format_netflow_bytes(bytes) when is_integer(bytes), do: "#{Float.round(bytes / 1_073_741_824, 2)} GB"

  def format_netflow_bytes(_), do: "—"

  def format_netflow_bps(nil), do: "0 bps"

  def format_netflow_bps(value) when is_integer(value) do
    format_netflow_bps(value * 1.0)
  end

  def format_netflow_bps(value) when is_float(value) do
    cond do
      value >= 1_000_000_000 -> "#{Float.round(value / 1_000_000_000, 2)} Gbps"
      value >= 1_000_000 -> "#{Float.round(value / 1_000_000, 2)} Mbps"
      value >= 1_000 -> "#{Float.round(value / 1_000, 1)} Kbps"
      value >= 0 -> "#{Float.round(value, 0)} bps"
      true -> "—"
    end
  end

  def format_netflow_bps(_), do: "—"

  defp to_int(value) when is_integer(value), do: value
  defp to_int(value) when is_float(value), do: trunc(value)

  defp to_int(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {parsed, ""} -> parsed
      _ -> 0
    end
  end

  defp to_int(_), do: 0
end
