defmodule ServiceRadarWebNGWeb.LogLive.NetflowSummaryOverview do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  import ServiceRadarWebNGWeb.LogLive.Index.TrafficLabels,
    only: [format_netflow_bps: 1, format_netflow_bytes: 1]

  alias ServiceRadarWebNGWeb.LogLive.Index, as: Panel

  def panel(assigns) do
    ~H"""
    <div :if={@view == "overview"} class="grid grid-cols-1 gap-3 sm:grid-cols-2 lg:grid-cols-5">
      <.ui_panel class="p-3">
        <div class="flex items-center justify-between">
          <div>
            <p class="text-sm font-medium text-sr-muted">Total Flows</p>
            <p class="text-2xl font-bold">{@total}</p>
          </div>
          <.icon name="hero-arrow-trending-up" class="h-8 w-8 text-sr-muted" />
        </div>
      </.ui_panel>

      <.ui_panel class="p-3">
        <div class="flex items-center justify-between">
          <div>
            <p class="text-sm font-medium text-sr-muted">TCP Flows</p>
            <p class="text-2xl font-bold">{@tcp}</p>
          </div>
          <.ui_badge variant="success">TCP</.ui_badge>
        </div>
      </.ui_panel>

      <.ui_panel class="p-3">
        <div class="flex items-center justify-between">
          <div>
            <p class="text-sm font-medium text-sr-muted">UDP Flows</p>
            <p class="text-2xl font-bold">{@udp}</p>
          </div>
          <.ui_badge variant="info">UDP</.ui_badge>
        </div>
      </.ui_panel>

      <.ui_panel class="p-3">
        <div class="flex items-center justify-between">
          <div>
            <p class="text-sm font-medium text-sr-muted">Other</p>
            <p class="text-2xl font-bold">{@other}</p>
          </div>
          <.ui_badge variant="ghost">Other</.ui_badge>
        </div>
      </.ui_panel>

      <.ui_panel class="p-3">
        <div class="flex items-center justify-between">
          <div>
            <p class="text-sm font-medium text-sr-muted">Total Bytes</p>
            <p class="text-2xl font-bold">{format_netflow_bytes(@total_bytes)}</p>
          </div>
          <.icon name="hero-circle-stack" class="h-8 w-8 text-sr-muted" />
        </div>
      </.ui_panel>
    </div>

    <.ui_panel :if={@view == "overview"} class="p-3">
      <div class="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
        <div class="min-w-0">
          <div class="text-xs uppercase tracking-wider text-sr-muted">
            Protocol Distribution
          </div>
          <div class="mt-2 flex flex-wrap items-center gap-2">
            <.ui_button
              size="xs"
              variant="ghost"
              class="rounded-full"
              patch={
                Panel.netflow_filter_patch(
                  @base_path,
                  @query,
                  @limit,
                  "proto",
                  "",
                  @patch_opts
                )
              }
            >
              All
            </.ui_button>
            <.ui_button
              size="xs"
              variant="ghost"
              class="rounded-full"
              patch={
                Panel.netflow_filter_patch(
                  @base_path,
                  @query,
                  @limit,
                  "proto",
                  "6",
                  @patch_opts
                )
              }
            >
              TCP
            </.ui_button>
            <.ui_button
              size="xs"
              variant="ghost"
              class="rounded-full"
              patch={
                Panel.netflow_filter_patch(
                  @base_path,
                  @query,
                  @limit,
                  "proto",
                  "17",
                  @patch_opts
                )
              }
            >
              UDP
            </.ui_button>
            <span class="text-xs text-sr-muted">
              Other: {Panel.format_compact_int(@other)}
            </span>
          </div>

          <div class="mt-3">
            <div class="text-xs uppercase tracking-wider text-sr-muted">
              Direction
            </div>
            <div class="mt-2 flex flex-wrap items-center gap-2">
              <.ui_button
                size="xs"
                variant="ghost"
                class="rounded-full"
                patch={
                  Panel.netflow_filter_patch(
                    @base_path,
                    @query,
                    @limit,
                    "direction",
                    "",
                    @patch_opts
                  )
                }
              >
                All
              </.ui_button>
              <.ui_button
                size="xs"
                variant="ghost"
                class="rounded-full"
                patch={
                  Panel.netflow_filter_patch(
                    @base_path,
                    @query,
                    @limit,
                    "direction",
                    "internal",
                    @patch_opts
                  )
                }
              >
                Internal
              </.ui_button>
              <.ui_button
                size="xs"
                variant="ghost"
                class="rounded-full"
                patch={
                  Panel.netflow_filter_patch(
                    @base_path,
                    @query,
                    @limit,
                    "direction",
                    "outbound",
                    @patch_opts
                  )
                }
              >
                Outbound
              </.ui_button>
              <.ui_button
                size="xs"
                variant="ghost"
                class="rounded-full"
                patch={
                  Panel.netflow_filter_patch(
                    @base_path,
                    @query,
                    @limit,
                    "direction",
                    "inbound",
                    @patch_opts
                  )
                }
              >
                Inbound
              </.ui_button>
              <.ui_button
                size="xs"
                variant="ghost"
                class="rounded-full"
                patch={
                  Panel.netflow_filter_patch(
                    @base_path,
                    @query,
                    @limit,
                    "direction",
                    "external",
                    @patch_opts
                  )
                }
              >
                External
              </.ui_button>
            </div>
          </div>
        </div>

        <div class="shrink-0">
          <.netflow_protocol_donut tcp={@tcp} udp={@udp} other={@other} />
        </div>
      </div>
    </.ui_panel>

    <div :if={@view == "overview"} class="grid grid-cols-1 gap-3 sm:grid-cols-2 lg:grid-cols-3">
      <.ui_panel class="p-3">
        <div class="flex items-center justify-between">
          <div>
            <p class="text-sm font-medium text-sr-muted">Avg Bandwidth</p>
            <p class="text-xl font-bold">
              {format_netflow_bps(Map.get(@summary, :avg_bps, 0.0))}
            </p>
          </div>
          <.icon name="hero-bolt" class="h-8 w-8 text-sr-muted" />
        </div>
      </.ui_panel>

      <.ui_panel class="p-3">
        <div class="flex items-center justify-between">
          <div>
            <p class="text-sm font-medium text-sr-muted">Avg PPS</p>
            <p class="text-xl font-bold">
              {Panel.format_netflow_pps(Map.get(@summary, :avg_pps, 0.0))}
            </p>
          </div>
          <.icon name="hero-signal" class="h-8 w-8 text-sr-muted" />
        </div>
      </.ui_panel>

      <.ui_panel class="p-3">
        <div class="flex items-center justify-between">
          <div>
            <p class="text-sm font-medium text-sr-muted">Total Packets</p>
            <p class="text-xl font-bold">
              {Panel.format_compact_int(Map.get(@summary, :total_packets, 0))}
            </p>
          </div>
          <.icon name="hero-inbox-stack" class="h-8 w-8 text-sr-muted" />
        </div>
      </.ui_panel>
    </div>
    """
  end

  attr(:tcp, :integer, required: true)
  attr(:udp, :integer, required: true)
  attr(:other, :integer, required: true)

  def netflow_protocol_donut(assigns) do
    total = max(assigns.tcp + assigns.udp + assigns.other, 1)
    tcp = assigns.tcp * 1.0
    udp = assigns.udp * 1.0
    other = assigns.other * 1.0

    # Simple donut chart using stroke dasharray. Keep it small and readable.
    r = 14
    c = 2 * :math.pi() * r

    tcp_len = c * (tcp / total)
    udp_len = c * (udp / total)
    other_len = c * (other / total)

    # Start at 12 o'clock.
    tcp_off = 0.0
    udp_off = tcp_off - tcp_len
    other_off = udp_off - udp_len

    assigns =
      assigns
      |> assign(:circumference, c)
      |> assign(:tcp_len, tcp_len)
      |> assign(:udp_len, udp_len)
      |> assign(:other_len, other_len)
      |> assign(:tcp_off, tcp_off)
      |> assign(:udp_off, udp_off)
      |> assign(:other_off, other_off)
      |> assign(:total, total)

    ~H"""
    <div class="flex items-center gap-3">
      <svg viewBox="0 0 40 40" class="h-12 w-12">
        <g transform="rotate(-90 20 20)">
          <circle
            cx="20"
            cy="20"
            r="14"
            fill="none"
            stroke-width="6"
            class="stroke-sr-line"
          />
          <circle
            cx="20"
            cy="20"
            r="14"
            fill="none"
            stroke-width="6"
            stroke-linecap="butt"
            class="stroke-emerald-400"
            stroke-dasharray={"#{@tcp_len} #{@circumference}"}
            stroke-dashoffset={@tcp_off}
          />
          <circle
            cx="20"
            cy="20"
            r="14"
            fill="none"
            stroke-width="6"
            stroke-linecap="butt"
            class="stroke-sky-400"
            stroke-dasharray={"#{@udp_len} #{@circumference}"}
            stroke-dashoffset={@udp_off}
          />
          <circle
            cx="20"
            cy="20"
            r="14"
            fill="none"
            stroke-width="6"
            stroke-linecap="butt"
            class="stroke-sr-muted/30"
            stroke-dasharray={"#{@other_len} #{@circumference}"}
            stroke-dashoffset={@other_off}
          />
        </g>
      </svg>

      <div class="text-xs font-mono text-sr-muted leading-tight">
        <div class="flex items-center gap-2">
          <span class="inline-block size-2 rounded-full bg-emerald-400"></span>
          <span>TCP {Panel.format_compact_int(@tcp)}</span>
        </div>
        <div class="flex items-center gap-2">
          <span class="inline-block size-2 rounded-full bg-sky-400"></span>
          <span>UDP {Panel.format_compact_int(@udp)}</span>
        </div>
      </div>
    </div>
    """
  end
end
