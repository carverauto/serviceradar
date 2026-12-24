defmodule ServiceRadarWebNGWeb.AuthoredDashboardLive.PanelSchedule do
  @moduledoc "When the panels of a dashboard reload, in milliseconds, spread so that they do not reload together."

  @first_spread_ms 30_000
  @catch_up_step_ms 250

  @doc """
  The delay of a panel's first reload: its interval, less a random part of up to
  half of it. It keeps the panels of a dashboard, and viewers who reconnect
  together, apart without making the first reload late.
  """
  @spec first_delay_ms(pos_integer()) :: pos_integer()
  def first_delay_ms(interval_ms), do: interval_ms - :rand.uniform(min(div(interval_ms, 2), @first_spread_ms))

  @doc """
  When each panel reloads after its tab was hidden. Panels whose time passed
  meanwhile follow one another in the given order; the others keep their time.
  """
  @spec catch_up([{id, integer()}], integer()) :: [{id, integer()}] when id: term()
  def catch_up(due, now) do
    {due, _next} =
      Enum.map_reduce(due, now, fn
        {id, due_at}, next when due_at <= now -> {{id, next}, next + @catch_up_step_ms}
        panel, next -> {panel, next}
      end)

    due
  end
end
