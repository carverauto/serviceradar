defmodule ServiceRadarWebNGWeb.LogLive.LogSummary do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.LogLive.Index, as: Panel
  alias ServiceRadarWebNGWeb.Stats.Query, as: StatsQuery

  attr(:summary, :map, required: true)
  attr(:service_scope, :any, default: nil)

  def log_summary(assigns) do
    total = assigns.summary.total
    fatal = assigns.summary.fatal
    error = assigns.summary.error
    warning = assigns.summary.warning
    info = assigns.summary.info
    debug = assigns.summary.debug

    assigns =
      assigns
      |> assign(:total, total)
      |> assign(:fatal, fatal)
      |> assign(:error, error)
      |> assign(:warning, warning)
      |> assign(:info, info)
      |> assign(:debug, debug)

    ~H"""
    <div id="logs-level-summary" class="rounded-xl border border-sr-line bg-sr-surface p-4 font-sans">
      <div class="mb-3 flex items-center justify-between">
        <div class="flex items-center gap-3">
          <div class="text-[11px] font-semibold uppercase tracking-wider text-sr-muted">
            Log Level Breakdown
          </div>
          <div class="text-sm font-semibold tracking-tight tabular-nums text-sr-ink">
            {Panel.format_compact_int(@total)}
            <span class="text-xs font-normal text-sr-muted">total (24h)</span>
          </div>
        </div>
        <div class="flex items-center gap-1">
          <.ui_button patch={~p"/observability/logs"} size="xs" variant="ghost">
            All Logs
          </.ui_button>
          <.ui_button
            patch={
              ~p"/observability/logs?#{%{q: StatsQuery.logs_severity_data_query([:fatal, :error], service_name: Panel.card_service_filter(@service_scope))}}"
            }
            size="xs"
            variant="danger"
          >
            Errors Only
          </.ui_button>
        </div>
      </div>
      <div class="grid grid-cols-2 sm:grid-cols-5 gap-3">
        <.level_stat
          label="Fatal"
          count={@fatal}
          total={@total}
          color="error"
          level={:fatal}
          service_scope={@service_scope}
        />
        <.level_stat
          label="Error"
          count={@error}
          total={@total}
          color="warning"
          level={:error}
          service_scope={@service_scope}
        />
        <.level_stat
          label="Warning"
          count={@warning}
          total={@total}
          color="info"
          level={:warning}
          service_scope={@service_scope}
        />
        <.level_stat
          label="Info"
          count={@info}
          total={@total}
          color="primary"
          level={:info}
          service_scope={@service_scope}
        />
        <.level_stat
          label="Debug"
          count={@debug}
          total={@total}
          color="success"
          level={:debug}
          service_scope={@service_scope}
        />
      </div>
    </div>
    """
  end

  attr(:label, :string, required: true)
  attr(:count, :integer, required: true)
  attr(:total, :integer, required: true)
  attr(:color, :string, required: true)
  attr(:level, :atom, required: true)
  attr(:service_scope, :any, default: nil)

  defp level_stat(assigns) do
    pct = if assigns.total > 0, do: round(assigns.count / assigns.total * 100), else: 0

    query =
      StatsQuery.logs_severity_data_query(assigns.level, service_name: Panel.card_service_filter(assigns.service_scope))

    assigns =
      assigns
      |> assign(:pct, pct)
      |> assign(:query, query)

    ~H"""
    <.link
      patch={~p"/observability/logs?#{%{q: @query}}"}
      class="group cursor-pointer rounded-lg bg-sr-subtle/50 p-3 transition-colors hover:bg-sr-subtle"
    >
      <div class="mb-1 flex items-center justify-between">
        <span class={["text-[11px] font-semibold tracking-wide", Panel.color_class(@color)]}>{@label}</span>
        <span class="text-[11px] tabular-nums text-sr-muted">{@pct}%</span>
      </div>
      <div class="text-xl font-semibold tracking-tight tabular-nums group-hover:text-sr-brand">
        {@count}
      </div>
      <div class="mt-2 h-1 overflow-hidden rounded-full bg-sr-control">
        <div class={["h-full rounded-full", Panel.color_bg(@color)]} style={"width: #{@pct}%"} />
      </div>
    </.link>
    """
  end
end
