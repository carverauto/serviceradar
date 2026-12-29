defmodule ServiceRadarUI.Charts.Uptime do
  @moduledoc "Server-rendered availability timelines."

  use Phoenix.Component

  @doc """
  Draws an uptime bar in the order supplied by the caller.

  Each segment has a `status` of `:online`, `:offline` or `:unknown`, a start
  `timestamp`, a tooltip `title` and a positive relative `width`. Widths can
  be durations or shares of the window, including partial edge buckets.
  """
  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :segments, :list, required: true
  attr :class, :any, default: nil

  def uptime_bar(assigns) do
    {buckets, total} =
      Enum.map_reduce(assigns.segments, 0, fn segment, x ->
        {{segment, x}, x + segment.width}
      end)

    assigns = assign(assigns, buckets: buckets, total: total)

    ~H"""
    <svg
      :if={@total > 0}
      id={@id}
      class={["sr-chart", "sr-chart-uptime", @class]}
      viewBox={"0 0 #{@total} 1"}
      preserveAspectRatio="none"
      width="100%"
      height="20"
      role="img"
      aria-label={@label}
      focusable="false"
    >
      <title>{@label}</title>
      <g :for={{segment, x} <- @buckets}>
        <rect
          class={segment_class(segment.status)}
          fill={segment_fill(segment.status)}
          x={x}
          width={segment.width}
          height="1"
          data-availability-status={segment.status}
          data-bucket-start={segment.timestamp}
          title={segment.title}
        >
          <title>{segment.title}</title>
        </rect>
        <line
          :if={x > 0}
          x1={x}
          x2={x}
          y1="0"
          y2="1"
          stroke="var(--sr-color-surface)"
          stroke-width="1"
          vector-effect="non-scaling-stroke"
          shape-rendering="crispEdges"
          pointer-events="none"
        />
      </g>
    </svg>
    """
  end

  defp segment_class(:online), do: "fill-emerald-500"
  defp segment_class(:offline), do: "fill-red-500"
  defp segment_class(:unknown), do: "fill-sr-line-strong"

  defp segment_fill(:online), do: "var(--color-emerald-500, oklch(69.6% 0.17 162.48))"
  defp segment_fill(:offline), do: "var(--color-red-500, oklch(63.7% 0.237 25.331))"
  defp segment_fill(:unknown), do: "var(--sr-color-line-strong)"
end
