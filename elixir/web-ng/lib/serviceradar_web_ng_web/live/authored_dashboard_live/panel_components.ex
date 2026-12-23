defmodule ServiceRadarWebNGWeb.AuthoredDashboardLive.PanelComponents do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNG.Dashboards.PanelData.Chart
  alias ServiceRadarWebNG.Dashboards.PanelData.Forecast
  alias ServiceRadarWebNG.Dashboards.PanelData.Gauge
  alias ServiceRadarWebNG.Dashboards.PanelData.Pivot
  alias ServiceRadarWebNG.Dashboards.PanelData.Stat
  alias ServiceRadarWebNG.Dashboards.PanelData.Table
  alias ServiceRadarWebNG.Dashboards.PanelData.Values
  alias ServiceRadarWebNGWeb.CameraGridLive

  attr(:panel, :map, required: true)
  attr(:result, :any, default: nil)
  attr(:trend, :any, default: nil)
  attr(:style, :string, default: nil)
  attr(:expanded_srql?, :boolean, default: false)
  attr(:can_manage?, :boolean, default: false)
  attr(:csv_data_url, :string, default: nil)
  attr(:timezone, :string, default: "Etc/UTC")
  attr(:socket, :any, default: nil, doc: "the dashboard's socket, which a camera grid is mounted in")

  def panel_result(%{result: {:ok, preview}} = assigns) do
    assigns =
      assigns
      |> assign(:rows, preview.rows)
      |> assign(:fields, preview.fields)

    ~H"""
    <article
      class="sr-authored-dashboard-panel rounded-lg border border-slate-800/80 bg-[#0f172a]/95 text-slate-100 shadow-xl shadow-cyan-950/20 backdrop-blur-md"
      style={@style}
    >
      <div class="flex shrink-0 flex-col gap-2 border-b border-slate-800/80 px-4 py-3 sm:flex-row sm:items-center sm:justify-between">
        <div class="min-w-0">
          <div class="flex flex-wrap items-center gap-2">
            <h2 class="truncate text-sm font-semibold text-slate-100">{@panel.title}</h2>
            <.ui_badge :if={refresh_interval_label(@panel)} size="xs" variant="ghost">
              {refresh_interval_label(@panel)}
            </.ui_badge>
          </div>
          <p class="mt-1 truncate font-mono text-xs text-slate-400">{@panel.srql_query}</p>
        </div>
        <div class="flex shrink-0 flex-wrap items-center gap-1">
          <.ui_badge size="sm" variant="outline" class="border-cyan-500/30 text-cyan-300">
            {@panel.visual_type}
          </.ui_badge>
          <.panel_action_menu
            panel={@panel}
            expanded_srql?={@expanded_srql?}
            can_manage?={@can_manage?}
            csv_data_url={@csv_data_url}
          />
        </div>
      </div>
      <div
        :if={@expanded_srql?}
        class="shrink-0 border-b border-slate-800/80 bg-slate-950/60 px-4 py-3"
      >
        <pre class="overflow-x-auto whitespace-pre-wrap font-mono text-xs"><%= @panel.srql_query %></pre>
      </div>
      <div class="sr-authored-dashboard-panel-body p-4">
        <CameraGridLive.grid
          :if={@panel.visual_type in [:camera_grid, "camera_grid"]}
          socket={@socket}
          panel_id={@panel.id}
          query={@result |> elem(1) |> Map.fetch!(:query)}
          config={@panel.visual_config || %{}}
          timezone={@timezone}
        />
        <.render_visual
          :if={@panel.visual_type not in [:camera_grid, "camera_grid"]}
          panel={@panel}
          rows={@rows}
          fields={@fields}
          trend={@trend}
          timezone={@timezone}
        />
      </div>
    </article>
    """
  end

  def panel_result(%{result: {:error, reason}} = assigns) do
    assigns = assign(assigns, :message, Values.format(reason))

    ~H"""
    <article
      class="sr-authored-dashboard-panel rounded-lg border border-error/30 bg-[#0f172a]/95 text-slate-100"
      style={@style}
    >
      <div class="flex shrink-0 flex-col gap-2 border-b border-error/20 px-4 py-3 sm:flex-row sm:items-center sm:justify-between">
        <h2 class="text-sm font-semibold">{@panel.title}</h2>
        <div class="flex shrink-0 flex-wrap items-center gap-1">
          <.panel_action_menu
            panel={@panel}
            expanded_srql?={@expanded_srql?}
            can_manage?={@can_manage?}
            csv_data_url={@csv_data_url}
          />
        </div>
      </div>
      <div
        :if={@expanded_srql?}
        class="shrink-0 border-b border-slate-800/80 bg-slate-950/60 px-4 py-3"
      >
        <pre class="overflow-x-auto whitespace-pre-wrap font-mono text-xs"><%= @panel.srql_query %></pre>
      </div>
      <div class="sr-authored-dashboard-panel-body p-4 text-sm text-error">
        Could not preview this query: {@message}
      </div>
    </article>
    """
  end

  def panel_result(assigns) do
    ~H"""
    <article
      class="sr-authored-dashboard-panel rounded-lg border border-slate-800/80 bg-[#0f172a]/95 p-4 text-sm text-slate-400"
      style={@style}
    >
      {@panel.title}
    </article>
    """
  end

  attr(:panel, :map, required: true)
  attr(:expanded_srql?, :boolean, default: false)
  attr(:can_manage?, :boolean, default: false)
  attr(:csv_data_url, :string, default: nil)

  def panel_action_menu(assigns) do
    ~H"""
    <.ui_dropdown align="end" menu_class="z-[80] w-52 max-w-52">
      <:trigger>
        <.ui_button
          type="button"
          aria-label={"Actions for #{@panel.title}"}
          title="Panel actions"
          size="xs"
          variant="ghost"
        >
          <.icon name="hero-ellipsis-vertical" class="size-4" />
        </.ui_button>
      </:trigger>
      <:item>
        <button type="button" phx-click="refresh_panel" phx-value-id={@panel.id}>
          <.icon name="hero-arrow-path" class="size-4" /> Refresh
        </button>
      </:item>
      <:item>
        <button type="button" phx-click="toggle_panel_srql" phx-value-id={@panel.id}>
          <.icon name="hero-code-bracket-square" class="size-4" />
          {if @expanded_srql?, do: "Hide SRQL", else: "View SRQL"}
        </button>
      </:item>
      <:item :if={@can_manage?}>
        <button type="button" phx-click="edit_panel" phx-value-id={@panel.id}>
          <.icon name="hero-pencil-square" class="size-4" /> Open in Builder
        </button>
      </:item>
      <:item :if={@can_manage?}>
        <button type="button" phx-click="duplicate_panel" phx-value-id={@panel.id}>
          <.icon name="hero-document-duplicate" class="size-4" /> Duplicate
        </button>
      </:item>
      <:item :if={@csv_data_url}>
        <a href={@csv_data_url} download={"#{safe_filename(@panel.title)}.csv"}>
          <.icon name="hero-arrow-down-tray" class="size-4" /> Export CSV
        </a>
      </:item>
      <:item :if={@can_manage?}>
        <button
          type="button"
          class="text-error"
          phx-click="delete_panel"
          phx-value-id={@panel.id}
          data-confirm={"Delete panel \"#{@panel.title}\"?"}
        >
          <.icon name="hero-trash" class="size-4" /> Delete
        </button>
      </:item>
    </.ui_dropdown>
    """
  end

  attr(:panel, :map, required: true)
  attr(:rows, :list, default: [])
  attr(:fields, :list, default: [])
  attr(:trend, :any, default: nil)
  attr(:timezone, :string, default: "Etc/UTC")

  def render_visual(%{panel: %{visual_type: type}} = assigns) when type in [:stat, "stat", :count, "count"] do
    assigns =
      assigns
      |> assign(:stat, Stat.build(assigns.panel, assigns.rows, assigns.fields))
      |> assign(:trend_summary, Stat.trend_summary(assigns[:trend], assigns.panel))

    ~H"""
    <div
      class="flex h-full min-h-0 items-center"
      role="group"
      aria-labelledby={"authored-dashboard-panel-#{@panel.id}-stat-label authored-dashboard-panel-#{@panel.id}-stat-value"}
    >
      <div>
        <div
          id={"authored-dashboard-panel-#{@panel.id}-stat-value"}
          class="text-4xl font-semibold tracking-normal text-slate-100"
        >
          <span>{@stat.text}</span><span class="text-xl text-slate-400">{@stat.unit}</span>
        </div>
        <div
          id={"authored-dashboard-panel-#{@panel.id}-stat-label"}
          class="mt-2 text-sm text-slate-400"
        >
          {@stat.label}
        </div>
        <div :if={@trend_summary} class="mt-2 text-xs text-slate-500">
          {Stat.trend_text(@trend_summary)}
        </div>
      </div>
    </div>
    """
  end

  def render_visual(%{panel: %{visual_type: type}} = assigns)
      when type in [:gauge, "gauge", :availability, "availability"] do
    assigns =
      assigns
      |> assign(:chart, assigns.panel |> Gauge.build(assigns.rows, assigns.fields) |> Map.put(:type, :gauge))
      |> assign(:trend_summary, Stat.trend_summary(assigns[:trend], assigns.panel))

    ~H"""
    <div class="flex h-full min-h-0 flex-col gap-2">
      <.dashboard_panel_chart
        id={"dashboard-panel-chart-#{@panel.id}"}
        chart={@chart}
        trend={@trend_summary}
        timezone={@timezone}
      />
    </div>
    """
  end

  def render_visual(%{panel: %{visual_type: type}} = assigns) when type in [:pivot, "pivot"] do
    assigns = assign(assigns, :pivot, Pivot.build(assigns.panel, assigns.rows, assigns.fields))

    ~H"""
    <div class="flex h-full min-h-0 flex-col gap-2">
      <div class="shrink-0 text-sm font-medium text-slate-100">Pivot Table</div>
      <div class="min-h-0 flex-1 overflow-auto rounded-lg border border-slate-800/80">
        <table class={ui_table_class(size: "sm")}>
          <thead>
            <tr>
              <th>{@pivot.row_label}</th>
              <th :for={column <- @pivot.columns}>
                <.table_cell
                  value={column.value}
                  type={@pivot.column_type}
                  renderer="text"
                  id={"authored-dashboard-pivot-#{safe_dom_id(@panel.id)}-column-#{column.index}"}
                  timezone={@timezone}
                />
              </th>
              <th>Total</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={row <- @pivot.rows}>
              <th>
                <.table_cell
                  value={row.value}
                  type={@pivot.row_type}
                  renderer="text"
                  id={"authored-dashboard-pivot-#{safe_dom_id(@panel.id)}-row-#{row.index}"}
                  timezone={@timezone}
                />
              </th>
              <td :for={column <- @pivot.columns}>
                {row.values[column.key] || Values.label(nil)}
              </td>
              <td>{row.total || Values.label(nil)}</td>
            </tr>
          </tbody>
        </table>
        <.empty_rows :if={@pivot.rows == []} />
      </div>
    </div>
    """
  end

  def render_visual(%{panel: %{visual_type: type}} = assigns)
      when type in [:line, "line", :area, "area", :bar, "bar", :category, "category"] do
    assigns = assign(assigns, :chart, chart(assigns.panel, assigns.rows, assigns.fields))

    ~H"""
    <.dashboard_panel_chart
      id={"dashboard-panel-chart-#{@panel.id}"}
      chart={@chart}
      timezone={@timezone}
    />
    """
  end

  def render_visual(assigns) do
    assigns = assign(assigns, :table, Table.build(assigns.panel, assigns.rows, assigns.fields))

    ~H"""
    <div class="h-full min-h-0 overflow-auto rounded-lg border border-slate-800/80">
      <table class={ui_table_class(size: "sm")}>
        <thead>
          <tr>
            <th :for={column <- @table.columns}>{column.label}</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={{row, row_index} <- Enum.with_index(@table.rows)}>
            <td :for={column <- @table.columns} class="max-w-64 truncate">
              <.table_cell
                id={"authored-dashboard-panel-#{@panel.id}-row-#{stable_row_id(row, row_index)}-#{safe_dom_id(column.field)}"}
                value={Table.cell(row, column)}
                type={column.type}
                renderer={column.renderer}
                timezone={@timezone}
              />
            </td>
          </tr>
        </tbody>
      </table>
      <.empty_rows :if={@rows == []} />
    </div>
    """
  end

  defp chart(panel, rows, fields) do
    if Forecast.panel?(panel, fields) do
      panel |> Forecast.build(rows, fields) |> Map.put(:type, :forecast)
    else
      panel |> Chart.build(rows, fields) |> Map.put(:type, :axis)
    end
  end

  defp safe_filename(value) do
    value
    |> to_string()
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.trim("-")
    |> case do
      "" -> "dashboard-panel"
      filename -> filename
    end
  end

  defp refresh_interval_label(%{refresh_interval_seconds: seconds}) when is_integer(seconds) and seconds > 0 do
    "Refresh #{format_duration(seconds)}"
  end

  defp refresh_interval_label(_panel), do: nil

  defp format_duration(seconds) when seconds < 60, do: "#{seconds}s"
  defp format_duration(seconds) when seconds < 3_600, do: "#{div(seconds, 60)}m"
  defp format_duration(seconds), do: "#{div(seconds, 3_600)}h"

  defp empty_rows(assigns) do
    ~H"""
    <div class="flex min-h-24 items-center justify-center text-sm text-sr-muted">
      No rows returned.
    </div>
    """
  end

  attr(:value, :any, default: nil)
  attr(:type, :atom, default: :string)
  attr(:renderer, :string, default: "text")
  attr(:id, :string, required: true)
  attr(:timezone, :string, default: "Etc/UTC")

  defp table_cell(assigns) do
    assigns = assign(assigns, :cell, table_cell_value(assigns.value, assigns.renderer))

    ~H"""
    <.user_time
      :if={timestamp_value?(@value, @type)}
      id={@id}
      value={@value}
      timezone={@timezone}
      style={:compact}
    />
    <%= if not timestamp_value?(@value, @type) do %>
      <%= case @cell do %>
        <% {:status, text, tone} -> %>
          <.ui_badge size="sm" variant={status_badge_variant(tone)} title={text}>
            <.icon name={status_icon(tone)} class="size-3" /> {text}
          </.ui_badge>
        <% {:boolean, true} -> %>
          <.ui_badge size="sm" variant="success" title="true">
            <.icon name="hero-check" class="size-3" /> true
          </.ui_badge>
        <% {:boolean, false} -> %>
          <.ui_badge size="sm" variant="error" title="false">
            <.icon name="hero-x-mark" class="size-3" /> false
          </.ui_badge>
        <% {:sparkline, values, title} -> %>
          <ServiceRadarUI.Charts.sparkline
            values={values}
            tone="brand"
            label="sparkline"
            class="h-6 w-28"
          />
          <span class="sr-only">{title}</span>
        <% {:json, summary, title} -> %>
          <span class="font-mono text-[11px]" title={title}>{summary}</span>
        <% {:text, text, title} -> %>
          <span title={title}>{text}</span>
      <% end %>
    <% end %>
    """
  end

  defp table_cell_value(value, renderer) when renderer in ["status", "status_icon", "icon"] do
    text = Values.format(value)
    {:status, text, Values.status_tone(value)}
  end

  defp table_cell_value(value, "sparkline") do
    case sparkline_numbers(value) do
      [] -> {:text, Values.format(value), Values.format(value)}
      numbers -> {:sparkline, numbers, Values.format(value)}
    end
  end

  defp table_cell_value(value, "boolean_icon") when is_boolean(value), do: {:boolean, value}
  defp table_cell_value(value, _renderer) when is_boolean(value), do: {:boolean, value}

  defp table_cell_value(value, "json_summary") when is_map(value) or is_list(value) do
    {:json, json_summary(value), Values.json(value)}
  end

  defp table_cell_value(value, _renderer) when is_map(value) or is_list(value) do
    {:json, json_summary(value), Values.json(value)}
  end

  defp table_cell_value(value, _renderer) when is_binary(value) do
    case decode_json_cell(value) do
      {:ok, decoded} -> {:json, json_summary(decoded), Values.json(decoded)}
      :error -> text_cell(value)
    end
  end

  defp table_cell_value(value, _renderer) do
    value |> Values.format() |> text_cell()
  end

  defp text_cell(text), do: {:text, text, text}

  defp decode_json_cell(value) do
    value = String.trim(value)

    if String.starts_with?(value, ["{", "["]) do
      case Jason.decode(value) do
        {:ok, decoded} when is_map(decoded) or is_list(decoded) -> {:ok, decoded}
        _ -> :error
      end
    else
      :error
    end
  end

  defp json_summary(value) when is_map(value) do
    keys = value |> Map.keys() |> Enum.map(&to_string/1)

    case keys do
      [] ->
        "0 fields"

      keys ->
        visible = keys |> Enum.take(3) |> Enum.join(", ")
        extra = max(length(keys) - 3, 0)
        suffix = if extra > 0, do: " +#{extra}", else: ""
        "#{length(keys)} #{plural_label("field", length(keys))}: #{visible}#{suffix}"
    end
  end

  defp json_summary(value) when is_list(value), do: "#{length(value)} #{plural_label("item", length(value))}"

  defp plural_label(label, 1), do: label
  defp plural_label(label, _count), do: label <> "s"

  defp sparkline_numbers(values) when is_list(values) do
    values
    |> Enum.map(&Values.numeric/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.take(40)
  end

  defp sparkline_numbers(_value), do: []

  defp status_badge_variant(:success), do: "success"
  defp status_badge_variant(:warning), do: "warning"
  defp status_badge_variant(:error), do: "error"
  defp status_badge_variant(_tone), do: "outline"

  defp status_icon(:success), do: "hero-check-circle"
  defp status_icon(:warning), do: "hero-exclamation-triangle"
  defp status_icon(:error), do: "hero-x-circle"
  defp status_icon(_tone), do: "hero-question-mark-circle"

  defp timestamp_value?(%DateTime{}, _type), do: true
  defp timestamp_value?(%NaiveDateTime{}, _type), do: true

  defp timestamp_value?(value, :datetime) when is_binary(value) do
    match?({:ok, _datetime, _offset}, DateTime.from_iso8601(value))
  end

  defp timestamp_value?(_value, _type), do: false

  defp stable_row_id(row, index) when is_map(row) do
    row
    |> first_present_row_identity()
    |> case do
      nil -> Integer.to_string(index)
      identity -> safe_dom_id(identity)
    end
  end

  defp stable_row_id(_row, index), do: Integer.to_string(index)

  defp first_present_row_identity(row) do
    Enum.find_value(["id", :id, "uid", :uid, "uuid", :uuid, "key", :key], fn key ->
      case Map.get(row, key) do
        value when value not in [nil, ""] -> value
        _value -> nil
      end
    end)
  end

  defp safe_dom_id(value) do
    value = to_string(value)

    cond do
      value == "" -> "value"
      Regex.match?(~r/\A[a-zA-Z0-9_-]+\z/, value) -> "s-#{value}"
      true -> "e-#{Base.url_encode64(value, padding: false)}"
    end
  end
end
