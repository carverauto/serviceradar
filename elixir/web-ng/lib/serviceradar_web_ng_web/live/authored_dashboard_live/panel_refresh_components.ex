defmodule ServiceRadarWebNGWeb.AuthoredDashboardLive.PanelRefreshComponents do
  @moduledoc "What a dashboard shows of a panel's refresh: its interval, a failed reload, and the editor's field."
  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNG.Dashboards.PanelData.Values
  alias ServiceRadarWebNG.Dashboards.PanelRefreshInterval

  attr :panel, :map, required: true

  def refresh_badge(assigns) do
    assigns = assign(assigns, :seconds, PanelRefreshInterval.for_panel(assigns.panel))

    ~H"""
    <.ui_badge :if={@seconds > 0} size="xs" variant="ghost">Refresh {duration(@seconds)}</.ui_badge>
    """
  end

  attr :reason, :any, required: true

  def refresh_error(assigns) do
    ~H"""
    <p
      class="shrink-0 border-b border-warning/30 px-4 py-2 text-xs text-warning"
      role="status"
      data-role="panel-refresh-error"
    >
      Could not refresh. These are the last results. {Values.format(@reason)}
    </p>
    """
  end

  attr :field, Phoenix.HTML.FormField, required: true

  def refresh_interval_field(assigns) do
    ~H"""
    <div>
      <.input
        field={@field}
        type="number"
        label="Refresh interval seconds"
        min="0"
        max={PanelRefreshInterval.max_seconds()}
        step="1"
      />
      <p class="mt-1 text-xs text-sr-muted">
        0 turns it off. The shortest is {PanelRefreshInterval.min_seconds()} seconds.
      </p>
    </div>
    """
  end

  defp duration(seconds) when rem(seconds, 3_600) == 0, do: "#{div(seconds, 3_600)}h"
  defp duration(seconds) when rem(seconds, 60) == 0, do: "#{div(seconds, 60)}m"
  defp duration(seconds), do: "#{seconds}s"
end
