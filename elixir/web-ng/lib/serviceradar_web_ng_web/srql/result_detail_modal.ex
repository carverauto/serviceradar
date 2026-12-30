defmodule ServiceRadarWebNGWeb.SRQL.ResultDetailModal do
  @moduledoc """
  Shared `<.ui_modal size="xl">` for inspecting any SRQL result row.

  For metric rows, renders an interactive `<.dashboard_panel_chart>` with
  `Auto / Line / Bar / Gauge` mode toggle, KPI strip (`Latest`, `Min`, `Avg`,
  `Max`, `Samples`), and async series history status. For all rows, renders
  humanized structured detail sections with zero raw JSON.
  """
  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.SRQL.ResultPresenter

  attr(:selected, :map, required: true)
  attr(:srql, :map, required: true)
  attr(:all_rows, :list, default: [])
  attr(:series_rows, :list, default: [])
  attr(:series_loading, :boolean, default: false)
  attr(:series_error, :string, default: nil)
  attr(:chart_mode, :string, default: "auto")
  attr(:timezone, :string, required: true)
  attr(:id_prefix, :string, default: "srql-result")
  attr(:close_event, :string, default: "close_srql_result_detail")
  attr(:chart_mode_event, :string, default: "select_srql_result_chart_mode")

  def render(assigns) do
    row = assigns.selected.row
    metric? = ResultPresenter.metric_row?(assigns.srql, row)
    sections = ResultPresenter.build_detail_sections(assigns.srql, row)

    assigns =
      assigns
      |> assign(:row, row)
      |> assign(:metric?, metric?)
      |> assign(:sections, sections)
      |> assign_metric_view(metric?, row)

    ~H"""
    <.ui_modal
      id={"#{@id_prefix}-detail-modal"}
      open={true}
      size="xl"
      on_cancel={@close_event}
    >
      <:title>
        <div class="min-w-0 pr-8">
          <div class="flex flex-wrap items-center gap-2">
            <span class="text-base font-semibold text-sr-ink">
              {if @metric?, do: "Metric Details", else: "Record Details"}
            </span>
            <.ui_badge :if={@metric? && @metric_type} variant="outline" size="xs">
              {@metric_type}
            </.ui_badge>
            <.ui_badge :if={@metric? && @metric_kind} variant="info" size="xs">
              {@metric_kind}
            </.ui_badge>
          </div>
          <p :if={@metric? && @metric_name} class="mt-0.5 truncate font-mono text-xs text-sr-muted">
            {@metric_name}
          </p>
        </div>
      </:title>

      <div class="space-y-5">
        <section
          :if={@metric?}
          id={"#{@id_prefix}-detail-chart-section"}
          class="space-y-4 rounded-xl border border-sr-line bg-sr-canvas/60 p-4"
        >
          <div class="flex flex-wrap items-center justify-between gap-2">
            <div class="flex items-center gap-2">
              <h3 class="text-xs font-semibold uppercase tracking-wide text-sr-muted">
                Visualization
              </h3>
              <.ui_badge variant="ghost" size="xs">
                {chart_type_label(@effective_type)}
              </.ui_badge>
              <span
                :if={@series_loading}
                class="inline-flex items-center gap-1.5 text-xs text-sr-muted"
              >
                <.ui_spinner size="xs" /> Loading history...
              </span>
            </div>

            <div
              class="inline-flex items-center gap-1 rounded-lg border border-sr-line bg-sr-surface p-0.5"
              role="group"
              aria-label="Chart visualization mode"
            >
              <.ui_button
                :for={mode <- ResultPresenter.chart_modes()}
                id={"#{@id_prefix}-chart-mode-#{mode}"}
                type="button"
                size="xs"
                variant={if @chart_mode == mode, do: "primary", else: "ghost"}
                active={@chart_mode == mode}
                phx-click={@chart_mode_event}
                phx-value-mode={mode}
              >
                {String.capitalize(mode)}
              </.ui_button>
            </div>
          </div>

          <div
            id={"#{@id_prefix}-detail-stats"}
            class="grid grid-cols-2 gap-2 sm:grid-cols-5"
          >
            <.kpi_tile label="Latest" value={@stats.latest} />
            <.kpi_tile label="Min" value={@stats.min} />
            <.kpi_tile label="Avg" value={@stats.avg} />
            <.kpi_tile label="Max" value={@stats.max} />
            <.kpi_tile label="Samples" value={Integer.to_string(@stats.count)} />
          </div>

          <p :if={@series_error} class="text-xs text-amber-700 dark:text-amber-300">
            Showing page samples only ({@series_error}).
          </p>

          <div
            :if={@series_points != []}
            class={[
              "w-full",
              if(@effective_type == :gauge, do: "h-48 min-h-48", else: "h-56 min-h-56")
            ]}
          >
            <.dashboard_panel_chart
              id={"#{@id_prefix}-detail-chart"}
              chart={@chart}
              timezone={@timezone}
            />
          </div>

          <div
            :if={@series_points == []}
            class="flex h-28 items-center justify-center rounded-lg border border-dashed border-sr-line text-xs text-sr-muted"
          >
            No numeric samples available for charting.
          </div>
        </section>

        <section
          :for={section <- @sections}
          id={"#{@id_prefix}-section-#{section_dom_id(section.title)}"}
          class="space-y-2.5"
        >
          <h3 class="text-xs font-semibold uppercase tracking-wide text-sr-muted">
            {section.title}
          </h3>
          <dl class="grid grid-cols-1 gap-x-4 gap-y-2.5 rounded-xl border border-sr-line bg-sr-surface p-4 sm:grid-cols-2 lg:grid-cols-3">
            <div
              :for={{field, fidx} <- Enum.with_index(section.fields)}
              class="min-w-0 space-y-0.5"
            >
              <dt class="text-[11px] font-medium text-sr-muted">{field.label}</dt>
              <dd class="break-words text-sm text-sr-ink">
                <.detail_field_value
                  id={"#{@id_prefix}-detail-#{section_dom_id(section.title)}-#{fidx}"}
                  field={field}
                  timezone={@timezone}
                />
              </dd>
            </div>
          </dl>
        </section>
      </div>

      <:actions>
        <.ui_button
          id={"#{@id_prefix}-modal-close"}
          type="button"
          variant="outline"
          size="sm"
          phx-click={@close_event}
        >
          Close
        </.ui_button>
      </:actions>
    </.ui_modal>
    """
  end

  defp assign_metric_view(assigns, false, _row) do
    assigns
    |> assign(:metric_name, nil)
    |> assign(:metric_type, nil)
    |> assign(:metric_kind, nil)
    |> assign(:effective_type, nil)
    |> assign(:series_points, [])
    |> assign(:stats, %{latest: "—", min: "—", avg: "—", max: "—", count: 0})
    |> assign(:chart, nil)
  end

  defp assign_metric_view(assigns, true, row) do
    source_rows =
      if assigns.series_rows == [] do
        assigns.all_rows
      else
        assigns.series_rows
      end

    meta = ResultPresenter.decode_structured(Map.get(row, "metadata"))
    meta = if is_map(meta), do: meta, else: %{}
    tags = ResultPresenter.decode_structured(Map.get(row, "tags"))
    tags = if is_map(tags), do: tags, else: %{}

    metric_name = Map.get(row, "metric_name") || Map.get(row, "series") || Map.get(row, "name")
    metric_type = normalize_badge_value(Map.get(row, "metric_type"))
    metric_kind = normalize_badge_value(Map.get(meta, "kind") || Map.get(row, "kind"))
    unit = ResultPresenter.infer_unit(to_string(metric_name || ""), row, meta, tags)
    points = ResultPresenter.build_series_points(source_rows, row)
    effective_type = ResultPresenter.resolve_visual_type(assigns.chart_mode, row, points)
    stats = ResultPresenter.build_stats(points, unit)
    chart = ResultPresenter.build_chart(effective_type, row, points, unit)

    assigns
    |> assign(:metric_name, metric_name && to_string(metric_name))
    |> assign(:metric_type, metric_type)
    |> assign(:metric_kind, metric_kind && String.capitalize(metric_kind))
    |> assign(:effective_type, effective_type)
    |> assign(:series_points, points)
    |> assign(:stats, stats)
    |> assign(:chart, chart)
  end

  defp normalize_badge_value(nil), do: nil

  defp normalize_badge_value(val) do
    trimmed = val |> to_string() |> String.trim()
    if trimmed == "" or String.downcase(trimmed) == "unknown", do: nil, else: trimmed
  end

  attr(:label, :string, required: true)
  attr(:value, :string, required: true)

  defp kpi_tile(assigns) do
    ~H"""
    <div class="rounded-lg border border-sr-line bg-sr-surface px-3 py-2">
      <div class="text-[11px] font-medium text-sr-muted">{@label}</div>
      <div class="mt-0.5 truncate text-sm font-semibold tabular-nums text-sr-ink">{@value}</div>
    </div>
    """
  end

  attr(:id, :string, required: true)
  attr(:field, :map, required: true)
  attr(:timezone, :string, required: true)

  defp detail_field_value(%{field: %{kind: :time, value: value}} = assigns) do
    assigns = assign(assigns, :value, value)

    ~H"""
    <.user_time
      id={@id}
      value={@value}
      timezone={@timezone}
      style={:full}
      class="font-mono text-xs"
    />
    """
  end

  defp detail_field_value(%{field: %{kind: :device_link, value: value}} = assigns) do
    assigns = assign(assigns, :value, value)

    ~H"""
    <.link
      navigate={~p"/devices/#{@value}"}
      class="font-mono text-xs text-sr-brand hover:underline"
    >
      {@value}
    </.link>
    """
  end

  defp detail_field_value(%{field: %{kind: :boolean, value: value}} = assigns) do
    assigns = assign(assigns, :value, value)

    ~H"""
    <.ui_badge variant={if @value, do: "success", else: "ghost"} size="xs">
      {if @value, do: "Yes", else: "No"}
    </.ui_badge>
    """
  end

  defp detail_field_value(%{field: %{kind: :badge, value: value}} = assigns) do
    assigns = assign(assigns, :value, value)

    ~H"""
    <.ui_badge variant={ServiceRadarWebNGWeb.UIComponents.badge_variant_for(@value)} size="xs">
      {@value}
    </.ui_badge>
    """
  end

  defp detail_field_value(%{field: %{kind: :badges, value: values}} = assigns) do
    assigns = assign(assigns, :values, values)

    ~H"""
    <div class="flex flex-wrap gap-1">
      <.ui_badge :for={item <- @values} variant="outline" size="xs">
        {item}
      </.ui_badge>
    </div>
    """
  end

  defp detail_field_value(assigns) do
    ~H"""
    <span class="text-xs text-sr-ink">{@field.value}</span>
    """
  end

  defp chart_type_label(:gauge), do: "Gauge"
  defp chart_type_label(:bar), do: "Bar Chart"
  defp chart_type_label(:area), do: "Area Chart"
  defp chart_type_label(_), do: "Line Chart"

  defp section_dom_id(title) do
    title
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.trim("-")
  end
end
