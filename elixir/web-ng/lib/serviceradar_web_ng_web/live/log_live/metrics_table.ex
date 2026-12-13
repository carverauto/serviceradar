defmodule ServiceRadarWebNGWeb.LogLive.MetricsTable do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  import ServiceRadarWebNGWeb.LogLive.Index, only: [metric_viz: 1]

  alias ServiceRadarWebNGWeb.Components.ServicePicker
  alias ServiceRadarWebNGWeb.LogLive.Index, as: Panel

  attr(:id, :string, required: true)
  attr(:metrics, :list, default: [])
  attr(:query, :string, default: "")
  attr(:timezone, :string, required: true)

  def metrics_table(assigns) do
    values =
      assigns.metrics
      |> Enum.filter(&is_map/1)
      |> Enum.map(&Panel.metric_value_ms/1)
      |> Enum.filter(&is_number/1)

    {min_v, max_v} =
      case values do
        [] -> {0.0, 0.0}
        _ -> {Enum.min(values), Enum.max(values)}
      end

    assigns =
      assigns
      |> assign(:min_v, min_v)
      |> assign(:max_v, max_v)

    ~H"""
    <div class="sr-ui-table-shell">
      <table id={@id} class={ui_table_class(size: "sm", zebra: true, class: "w-full")}>
        <thead>
          <tr>
            <th class="whitespace-nowrap text-xs font-semibold text-sr-muted bg-sr-subtle/60 w-40">
              Time
            </th>
            <th class="whitespace-nowrap text-xs font-semibold text-sr-muted bg-sr-subtle/60 w-40">
              Service
            </th>
            <th class="whitespace-nowrap text-xs font-semibold text-sr-muted bg-sr-subtle/60 w-36">
              Type
            </th>
            <th class="whitespace-nowrap text-xs font-semibold text-sr-muted bg-sr-subtle/60">
              Operation
            </th>
            <th class="whitespace-nowrap text-xs font-semibold text-sr-muted bg-sr-subtle/60 w-24 text-right">
              Value
            </th>
            <th class="whitespace-nowrap text-xs font-semibold text-sr-muted bg-sr-subtle/60 w-32">
              Trend
            </th>
            <th class="whitespace-nowrap text-xs font-semibold text-sr-muted bg-sr-subtle/60 w-20 text-right">
              Logs
            </th>
          </tr>
        </thead>
        <tbody>
          <tr :if={@metrics == []}>
            <td colspan="7" class="text-sm text-sr-muted py-8 text-center">
              No metrics found.
            </td>
          </tr>

          <%= for {metric, idx} <- Enum.with_index(@metrics) do %>
            <tr id={"#{@id}-row-#{idx}"} class="hover:bg-sr-subtle/40 transition-colors">
              <td class="whitespace-nowrap text-xs font-mono">
                <% time = Panel.timestamp_meta(Map.get(metric, "timestamp")) %>
                <.user_time
                  id={
                    "metric-time-#{@id}-row-#{Panel.signal_time_key(metric, ["span_id", "trace_id"], idx)}"
                  }
                  value={time.value}
                  timezone={@timezone}
                  style={:full}
                  fallback={time.fallback}
                />
              </td>
              <td
                class="whitespace-nowrap text-xs truncate max-w-[14rem]"
                title={Map.get(metric, "service_name")}
              >
                <ServicePicker.service_row_link
                  id={"#{@id}-row-#{idx}-service"}
                  name={Map.get(metric, "service_name")}
                  tab="metrics"
                  query={@query}
                />
              </td>
              <td
                class="whitespace-nowrap text-xs truncate max-w-[10rem]"
                title={Map.get(metric, "metric_type")}
              >
                <span class="inline-flex items-center gap-2">
                  <.ui_badge size="sm" variant={Panel.metric_type_badge_variant(metric)}>
                    {Panel.metric_type_label(metric)}
                  </.ui_badge>
                </span>
              </td>
              <td class="text-xs truncate max-w-[28rem]" title={Panel.metric_operation(metric)}>
                <.link
                  :if={is_binary(Map.get(metric, "span_id")) and Map.get(metric, "span_id") != ""}
                  navigate={~p"/observability/metrics/#{Map.get(metric, "span_id")}"}
                  class="text-sr-brand hover:underline"
                >
                  {Panel.metric_operation(metric)}
                </.link>
                <span :if={
                  not (is_binary(Map.get(metric, "span_id")) and Map.get(metric, "span_id") != "")
                }>
                  {Panel.metric_operation(metric)}
                </span>
              </td>
              <td class="whitespace-nowrap text-right">
                <% val_ms = Panel.metric_value_ms(metric) %>
                <span
                  class={[
                    "inline-flex min-w-[3.25rem] items-center justify-end rounded-md px-1.5 py-0.5 font-mono text-xs tabular-nums",
                    Panel.duration_ms_class(val_ms)
                  ]}
                  title={Panel.duration_ms_title(val_ms)}
                >
                  {Panel.format_metric_value(metric)}
                </span>
                <span
                  :if={Panel.cumulative_metric?(metric)}
                  class="ml-1 font-sans text-[10px] text-sr-muted"
                  title="Raw cumulative counter value; rate rendering arrives with OTLP metric points"
                >
                  cumulative
                </span>
              </td>
              <td class="whitespace-nowrap text-xs">
                <.metric_viz metric={metric} />
              </td>
              <td class="whitespace-nowrap text-xs text-right">
                <.ui_icon_button
                  :if={is_binary(Map.get(metric, "trace_id")) and Map.get(metric, "trace_id") != ""}
                  navigate={Panel.correlate_metric_href(metric)}
                  size="xs"
                  variant="ghost"
                  title="View correlated logs"
                  aria-label="View correlated logs"
                >
                  <.icon name="hero-arrow-top-right-on-square" class="size-4" />
                </.ui_icon_button>
                <span
                  :if={
                    not (is_binary(Map.get(metric, "trace_id")) and Map.get(metric, "trace_id") != "")
                  }
                  class="text-sr-muted"
                >
                  —
                </span>
              </td>
            </tr>
          <% end %>
        </tbody>
      </table>
    </div>
    """
  end
end
