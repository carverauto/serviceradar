defmodule ServiceRadarWebNGWeb.DeviceLive.MetricSectionComponents do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  import ServiceRadarWebNGWeb.DeviceLive.WorkloadComponents, only: [workload_table: 1]
  import ServiceRadarWebNGWeb.MetricWindowComponents, only: [metric_window_controls: 1]

  alias ServiceRadarWebNGWeb.DeviceLive.SysmonMetrics.Query
  alias ServiceRadarWebNGWeb.MetricWindowComponents
  alias ServiceRadarWebNGWeb.SRQL.ResultPresenter

  attr(:sections, :list, default: [])
  attr(:device_uid, :string, required: true)
  attr(:timezone, :string, required: true)
  attr(:chart_focus, :any, default: nil)
  attr(:time_range, :string, default: MetricWindowComponents.default_range())
  attr(:metrics_loading, :boolean, default: false)

  def metric_sections_content(assigns) do
    assigns =
      assign(
        assigns,
        :window_controls_visible,
        assigns.sections != [] or assigns.time_range != MetricWindowComponents.default_range()
      )

    ~H"""
    <.metric_window_controls
      :if={@window_controls_visible}
      id={"device-#{@device_uid}-metric-window"}
      range={@time_range}
      event="sysmon_set_range"
      custom_event="sysmon_set_custom_range"
      custom_submit_label="Apply"
      custom_hint="Show these charts for a specific period. Times are UTC."
    />
    <p
      :if={match?({:ok, _, _}, MetricWindowComponents.absolute_bounds(@time_range))}
      id={"device-#{@device_uid}-metric-window-bounds"}
      class="text-right text-xs text-sr-muted"
    >
      <% {:ok, range_start, range_end} = MetricWindowComponents.absolute_bounds(@time_range) %>
      <.user_time
        id={"device-#{@device_uid}-metric-window-start"}
        value={range_start}
        timezone={@timezone}
        style={:compact}
        fallback=""
      /> –
      <.user_time
        id={"device-#{@device_uid}-metric-window-end"}
        value={range_end}
        timezone={@timezone}
        style={:compact}
        fallback=""
      />
    </p>
    <p
      :if={@window_controls_visible and @sections == [] and not @metrics_loading}
      id={"device-#{@device_uid}-metric-window-empty"}
      class="rounded-xl border border-sr-line bg-sr-surface px-4 py-3 text-sm text-sr-muted"
    >
      No metrics in this window.
    </p>

    <%= for {section, section_index} <- Enum.with_index(@sections) do %>
      <div class="rounded-xl border border-sr-line bg-sr-surface">
        <div class="px-4 py-3 border-b border-sr-line flex items-center justify-between gap-3">
          <div class="flex items-center gap-3">
            <span class="text-sm font-semibold">{section.title}</span>
            <span class="text-xs text-sr-muted">{section.subtitle}</span>
            <span
              :if={Map.get(section, :subtitle_time)}
              class="text-xs text-sr-muted"
            >
              · centered at
              <.user_time
                id={"device-#{@device_uid}-#{section.key}-#{section_index}-subtitle-time"}
                value={Map.get(section, :subtitle_time)}
                timezone={@timezone}
                style={:compact}
                fallback=""
              />
            </span>
          </div>
          <div class="flex items-center gap-3">
            <div
              :if={is_map(Map.get(section, :header_stats))}
              class="flex items-center gap-2 text-[11px] text-sr-muted"
            >
              <% stats = Map.get(section, :header_stats) %>
              <span class="font-mono">min {format_metric_value(Map.get(stats, :min), section)}</span>
              <span class="font-mono">avg {format_metric_value(Map.get(stats, :avg), section)}</span>
              <span class="font-mono">max {format_metric_value(Map.get(stats, :max), section)}</span>
            </div>
            <div
              :if={is_number(Map.get(section, :header_value))}
              class="flex items-center gap-2"
            >
              <% header_value = Map.get(section, :header_value) %>
              <div
                :if={percent_metric?(section)}
                class="h-1.5 w-20 rounded-full bg-sr-subtle overflow-hidden"
              >
                <div
                  class="h-full bg-accent"
                  style={"width: #{percent_width(header_value)}%"}
                />
              </div>
              <span class="text-xs font-mono">{format_metric_value(header_value, section)}</span>
            </div>
          </div>
        </div>

        <div :if={is_binary(section.error)} class="px-4 py-3 text-sm text-sr-muted">
          {section.error}
        </div>

        <div :if={is_nil(section.error)}>
          <%= cond do %>
            <% section.key == "workloads" -> %>
              <.workload_table rows={section.rows} device_uid={@device_uid} timezone={@timezone} />
            <% section.key == "processes" -> %>
              <.process_metrics_table
                id={"device-#{@device_uid}-processes"}
                rows={Map.get(section, :rows, [])}
                empty_message="No process metrics yet."
              />
            <% true -> %>
              <%= for {panel, idx} <- Enum.with_index(section.panels) do %>
                <.live_component
                  module={panel.plugin}
                  id={"device-#{@device_uid}-#{section.key}-#{panel.id}-#{idx}"}
                  title={Map.get(panel, :title) || section.title}
                  panel_assigns={panel_assigns(panel, @chart_focus, @timezone, @time_range)}
                />
              <% end %>
          <% end %>
        </div>
      </div>
    <% end %>
    """
  end

  attr(:id, :string, required: true)
  attr(:rows, :list, default: [])
  attr(:empty_message, :string, default: "No process metrics yet.")

  defp process_metrics_table(assigns) do
    ~H"""
    <div tabindex="0" role="region" aria-label="Process metrics" class="overflow-x-auto">
      <table id={@id} class={ui_table_class(size: "sm", zebra: true, class: "w-full")}>
        <thead>
          <tr>
            <th class="whitespace-nowrap bg-sr-subtle/60 text-xs font-semibold text-sr-muted">
              Process
            </th>
            <th class="whitespace-nowrap bg-sr-subtle/60 text-right text-xs font-semibold text-sr-muted">
              PID
            </th>
            <th class="whitespace-nowrap bg-sr-subtle/60 text-right text-xs font-semibold text-sr-muted">
              CPU %
            </th>
            <th class="whitespace-nowrap bg-sr-subtle/60 text-right text-xs font-semibold text-sr-muted">
              Memory %
            </th>
          </tr>
        </thead>
        <tbody>
          <tr :if={@rows == []}>
            <td colspan="4" class="py-8 text-center text-sm text-sr-muted">
              {@empty_message}
            </td>
          </tr>
          <tr
            :for={{row, idx} <- Enum.with_index(@rows)}
            id={"#{@id}-row-#{idx}"}
            class="hover:bg-sr-subtle/40"
          >
            <td class="max-w-[24rem] truncate text-xs font-medium text-sr-ink">
              {Map.get(row, "process") || Map.get(row, "name") || "—"}
            </td>
            <td class="whitespace-nowrap text-right font-mono text-xs tabular-nums text-sr-muted">
              {format_process_value(Map.get(row, "pid"), nil)}
            </td>
            <td class="whitespace-nowrap text-right font-mono text-xs tabular-nums text-sr-ink">
              {format_process_value(Map.get(row, "cpu_pct"), "%")}
            </td>
            <td class="whitespace-nowrap text-right font-mono text-xs tabular-nums text-sr-ink">
              {format_process_value(Map.get(row, "memory_pct"), "%")}
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  defp format_process_value(nil, _unit), do: "—"
  defp format_process_value(value, unit), do: ResultPresenter.format_metric_value(value, unit).text

  defp format_pct(value) when is_float(value), do: :erlang.float_to_binary(value, decimals: 1)
  defp format_pct(value) when is_integer(value), do: Integer.to_string(value)
  defp format_pct(_), do: "—"

  defp format_metric_value(value, section) do
    case metric_unit(section) do
      :percent -> "#{format_pct(value)}%"
      :count -> format_count(value)
      _ -> format_pct(value)
    end
  end

  defp format_count(value) when is_integer(value), do: Integer.to_string(value)

  defp format_count(value) when is_float(value) do
    if value == Float.round(value, 0) do
      value |> round() |> Integer.to_string()
    else
      :erlang.float_to_binary(value, decimals: 1)
    end
  end

  defp format_count(_), do: "—"

  defp percent_metric?(section), do: metric_unit(section) == :percent

  defp metric_unit(section) when is_map(section), do: Map.get(section, :unit, :percent)
  defp metric_unit(_), do: :percent

  defp percent_width(value) when is_number(value) do
    value = value * 1.0

    cond do
      value < 0.0 -> 0.0
      value > 100.0 -> 100.0
      true -> value
    end
  end

  defp percent_width(_), do: 0

  defp panel_assigns(panel, chart_focus, timezone, time_range) do
    panel.assigns
    |> Map.put(:compact, true)
    |> Map.put(:timezone, timezone)
    |> Map.put(:time_window, Query.window_bounds(time_range))
    |> maybe_put_chart_focus(chart_focus)
  end

  defp maybe_put_chart_focus(assigns, %{row: %{} = row, kind: kind}) do
    case chart_focus(row, kind) do
      nil -> assigns
      focus -> Map.put(assigns, :chart_focus, focus)
    end
  end

  defp maybe_put_chart_focus(assigns, _chart_focus), do: assigns

  defp chart_focus(row, kind) do
    case first_present(row, ["time", "timestamp", "window_ended_at", "projected_exhaustion_at"]) do
      nil ->
        nil

      timestamp ->
        %{
          timestamp: timestamp,
          label: focus_label(row, kind),
          severity: value(row, "severity") || value(row, "status"),
          series: first_present(row, ["series", "series_key", "metric_name", "resource_key"]),
          series_key: value(row, "series_key"),
          metric_name: value(row, "metric_name"),
          resource_key: value(row, "resource_key"),
          window_minutes: 15
        }
    end
  end

  defp focus_label(row, "capacity") do
    value(row, "resource_label") || value(row, "metric_name") || "Capacity finding"
  end

  defp focus_label(row, _kind) do
    value(row, "finding_title") || value(row, "metric_name") || "Anomaly finding"
  end

  defp first_present(row, keys) do
    Enum.find_value(keys, fn key ->
      case value(row, key) do
        nil -> nil
        value when is_binary(value) -> if String.trim(value) == "", do: nil, else: value
        value -> value
      end
    end)
  end

  defp value(row, key) when is_map(row), do: Map.get(row, key) || Map.get(row, known_atom_key(key))

  defp known_atom_key("finding_title"), do: :finding_title
  defp known_atom_key("metric_name"), do: :metric_name
  defp known_atom_key("projected_exhaustion_at"), do: :projected_exhaustion_at
  defp known_atom_key("resource_key"), do: :resource_key
  defp known_atom_key("resource_label"), do: :resource_label
  defp known_atom_key("series"), do: :series
  defp known_atom_key("series_key"), do: :series_key
  defp known_atom_key("severity"), do: :severity
  defp known_atom_key("status"), do: :status
  defp known_atom_key("time"), do: :time
  defp known_atom_key("timestamp"), do: :timestamp
  defp known_atom_key("window_ended_at"), do: :window_ended_at
  defp known_atom_key(_key), do: nil
end
