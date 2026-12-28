defmodule ServiceRadarWebNGWeb.DashboardLive.Index.ObservabilityPanel do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.DashboardLive.Index.Common
  alias ServiceRadarWebNGWeb.DashboardLive.Index.EventsPanel
  alias ServiceRadarWebNGWeb.DashboardLive.Index.MetricsPanel
  alias ServiceRadarWebNGWeb.DashboardLive.Window
  alias ServiceRadarWebNGWeb.DashboardLive.WindowRefresh

  attr(:events_window, :string, default: "last_24h")
  attr(:window_errors, :map, default: %{})
  attr(:window_requests, :map, default: %{})
  attr(:security_trend, :list, default: [])
  attr(:security_trend_max, :any, default: 0)
  attr(:observability_metrics, :list, default: [])
  attr(:timezone, :string, default: "Etc/UTC")

  def render(assigns) do
    ~H"""
    <Common.panel title="Events Over Time" class="sr-ops-observability-panel">
      <:actions>
        <select
          id="dashboard-events-window"
          phx-hook="DashboardWindowSelect"
          data-window-kind="events"
          aria-busy={to_string(WindowRefresh.busy?(@window_requests, "events"))}
          data-window={@events_window}
          class="sr-ops-select"
          aria-label="Events time window"
        >
          <option
            :for={{value, label} <- Window.options()}
            value={value}
            selected={value == @events_window}
          >
            {label}
          </option>
        </select>
      </:actions>
      <p :if={@window_errors["events"]} role="alert" class="p-3 text-sm text-sr-muted">
        {@window_errors["events"]}
      </p>
      <div class="sr-ops-observability-split" data-testid="observability-split">
        <section class="sr-ops-observability-pane" aria-label="Events over time">
          <EventsPanel.render
            security_trend={@security_trend}
            security_trend_max={@security_trend_max}
            timezone={@timezone}
            embedded
          />
        </section>
        <section class="sr-ops-observability-pane" aria-label="Observability metrics">
          <h3>Metrics</h3>
          <MetricsPanel.render observability_metrics={@observability_metrics} embedded />
        </section>
      </div>
    </Common.panel>
    """
  end
end
