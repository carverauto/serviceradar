defmodule ServiceRadarWebNGWeb.Observability.AnomalyChart do
  @moduledoc "Measurement history shared by anomaly event and alert details."
  use Phoenix.Component

  alias ServiceRadarWebNGWeb.Observability.AnomalyMetricQueries

  require Phoenix.LiveView

  @side_seconds 7200

  def assign_chart(socket, nil, _srql), do: assign(socket, :measurement, nil)

  def assign_chart(socket, ctx, srql) do
    scope = socket.assigns.current_scope

    Phoenix.LiveView.assign_async(
      socket,
      :measurement,
      fn ->
        case load(srql, ctx, scope) do
          {:ok, panels} -> {:ok, %{measurement: panels}}
          {:error, reason} -> {:error, reason}
        end
      end,
      reset: true
    )
  end

  def load(srql, %{event_time: %DateTime{} = time} = ctx, scope) do
    range = AnomalyMetricQueries.time_range(time, @side_seconds)
    ctx = AnomalyMetricQueries.resolve_device(srql, ctx, scope)
    AnomalyMetricQueries.load(srql, ctx, range, scope)
  end

  def load(_, _, _), do: {:ok, []}

  attr :ctx, :map, required: true
  attr :measurement, :any, required: true
  attr :timezone, :string, required: true
  attr :source, :atom, values: [:alert, :event], required: true

  def chart(assigns) do
    ~H"""
    <section class="min-w-0 space-y-2" id={"#{@source}-measurement-history"}>
      <h3 class="text-xs font-semibold uppercase tracking-wide text-sr-muted">Metric context</h3>
      <.async_result :let={panels} assign={@measurement}>
        <:loading>Loading measurement history…</:loading>
        <:failed :let={_reason}>Could not load the measurement history.</:failed>
        <p :if={panels == []} class="text-sm text-sr-muted">
          We couldn’t match this {@source} to a single measurement history for this time.
        </p>
        <p :if={panels != []} class="text-xs text-sr-muted">
          {if @source == :alert,
            do: "The dashed line marks when the alert triggered.",
            else: "The dashed line marks when ServiceRadar recorded this event."}
          <span :if={AnomalyMetricQueries.kind(@ctx) == :rate}>
            Each point shows the average rate over one minute.
          </span>
          <span :if={AnomalyMetricQueries.kind(@ctx) == :host_cpu}>
            Each point averages all CPU cores over 30 seconds.
          </span>
        </p>
        <.panel
          :for={{panel, idx} <- Enum.with_index(panels)}
          panel={panel}
          id={"#{@source}-anomaly-metric-#{idx}"}
          title={panel.title}
          focus={focus(@ctx, @source, panel.title)}
          timezone={@timezone}
        />
      </.async_result>
    </section>
    """
  end

  attr :id, :string, required: true
  attr :panel, :map, required: true
  attr :title, :string, required: true
  attr :timezone, :string, required: true
  attr :focus, :map, default: nil

  def panel(assigns) do
    ~H"""
    <.live_component
      module={@panel.plugin}
      id={@id}
      title={@title}
      panel_assigns={detail_panel_assigns(@panel, @focus, @timezone)}
    />
    """
  end

  defp detail_panel_assigns(panel, chart_focus, timezone) do
    panel.assigns
    |> Map.put(:compact, true)
    |> Map.put(:timezone, timezone)
    |> maybe_put_detail_chart_focus(chart_focus)
  end

  defp maybe_put_detail_chart_focus(assigns, nil), do: assigns

  defp maybe_put_detail_chart_focus(assigns, focus) do
    assigns
    |> Map.put(:chart_focus, focus)
    |> append_panel_list(:annotations, Map.get(focus, :annotations, []))
    |> append_panel_list(:reference_lines, Map.get(focus, :reference_lines, []))
    |> append_panel_list(:chart_overlays, Map.get(focus, :chart_overlays, []))
  end

  defp append_panel_list(assigns, _key, []), do: assigns

  defp append_panel_list(assigns, key, items) do
    existing =
      case Map.get(assigns, key) do
        list when is_list(list) -> list
        _ -> []
      end

    Map.put(assigns, key, existing ++ items)
  end

  defp focus(ctx, source, series) do
    %{
      timestamp: ctx.event_time,
      label: if(source == :alert, do: "Alert triggered", else: "Event recorded"),
      severity: ctx.severity,
      series: series,
      series_key: ctx.series_key,
      metric_name: ctx.metric_name,
      before_seconds: @side_seconds,
      after_seconds: @side_seconds
    }
  end
end
