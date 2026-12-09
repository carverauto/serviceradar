defmodule ServiceRadarWebNGWeb.LogLive.Index.TimeseriesChart do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  import ServiceRadarWebNGWeb.LogLive.Index.TrafficLabels,
    only: [format_netflow_bps: 1, format_netflow_bytes: 1]

  alias ServiceRadarWebNGWeb.Netflow.RangeSelection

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
