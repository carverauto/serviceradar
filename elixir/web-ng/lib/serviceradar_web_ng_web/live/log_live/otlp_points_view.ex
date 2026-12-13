defmodule ServiceRadarWebNGWeb.LogLive.OtlpPointsView do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.LogLive.Index, as: Panel
  alias ServiceRadarWebNGWeb.ObservabilityPaths

  attr(:names, :list, default: [])
  attr(:selected, :any, default: nil)
  attr(:series, :list, default: [])
  attr(:srql, :map, required: true)
  attr(:limit, :integer, required: true)

  def otlp_points_view(assigns) do
    ~H"""
    <div class="grid grid-cols-1 lg:grid-cols-3 gap-4">
      <div class="lg:col-span-1 overflow-x-auto">
        <table id="otlp-metric-names" class={ui_table_class(size: "sm", zebra: true, class: "w-full")}>
          <thead>
            <tr>
              <th class="whitespace-nowrap text-xs font-semibold text-sr-muted bg-sr-subtle/60">
                Metric
              </th>
              <th class="whitespace-nowrap text-xs font-semibold text-sr-muted bg-sr-subtle/60 w-24">
                Type
              </th>
              <th class="whitespace-nowrap text-xs font-semibold text-sr-muted bg-sr-subtle/60 w-16">
                Unit
              </th>
              <th class="whitespace-nowrap text-xs font-semibold text-sr-muted bg-sr-subtle/60 w-20 text-right">
                Points
              </th>
            </tr>
          </thead>
          <tbody>
            <tr :if={@names == []}>
              <td colspan="4" class="text-sm text-sr-muted py-8 text-center">
                No OTLP metric points found in the active window.
              </td>
            </tr>
            <%= for {entry, idx} <- Enum.with_index(@names) do %>
              <tr
                id={"otlp-metric-name-#{idx}"}
                class={[
                  "hover:bg-sr-subtle/40 transition-colors",
                  @selected == entry.name && "bg-sr-subtle/60"
                ]}
              >
                <td class="text-xs max-w-[16rem]">
                  <.link
                    patch={otlp_metric_href(@srql, @limit, entry.name)}
                    class="text-sr-brand hover:underline font-mono break-all"
                  >
                    {entry.name}
                  </.link>
                </td>
                <td class="whitespace-nowrap text-xs">
                  <.ui_badge size="sm" variant={otlp_type_badge_variant(entry.type)}>
                    {entry.type || "—"}
                  </.ui_badge>
                </td>
                <td class="whitespace-nowrap text-xs">{entry.unit || "—"}</td>
                <td class="whitespace-nowrap text-xs font-mono text-right">
                  {Panel.format_compact_int(entry.points)}
                </td>
              </tr>
            <% end %>
          </tbody>
        </table>
      </div>

      <div class="lg:col-span-2">
        <div :if={is_nil(@selected)} class="text-sm text-sr-muted py-8 text-center">
          Select a metric to load its recent points.
        </div>
        <div :if={is_binary(@selected)}>
          <div class="mb-3 flex flex-wrap items-center gap-2">
            <span class="font-mono text-sm font-semibold break-all">{@selected}</span>
            <.ui_badge :if={@series != []} size="sm" variant="ghost">
              temporality: {otlp_temporality_label(List.first(@series))}
            </.ui_badge>
            <span class="text-xs text-sr-muted">
              {length(@series)} series · grouped by attributes
            </span>
          </div>
          <div :if={@series == []} class="text-sm text-sr-muted py-8 text-center">
            No points found for this metric.
          </div>
          <div class="space-y-2">
            <%= for {series, idx} <- Enum.with_index(@series) do %>
              <.otlp_series_card series={series} idx={idx} />
            <% end %>
          </div>
        </div>
      </div>
    </div>
    """
  end

  attr(:series, :map, required: true)
  attr(:idx, :integer, required: true)

  defp otlp_series_card(assigns) do
    ~H"""
    <div
      id={"otlp-series-#{@idx}"}
      class="rounded-xl border border-sr-line bg-sr-surface p-3 flex flex-wrap items-center gap-3"
    >
      <div class="min-w-0 flex-1">
        <div
          class="text-xs font-mono text-sr-muted truncate max-w-[28rem]"
          title={@series.attributes || @series.attributes_hash}
        >
          {@series.attributes || "(no attributes)"}
        </div>
        <div class="mt-1 flex items-center gap-2 text-[10px] text-sr-muted">
          <.ui_badge size="sm" variant={otlp_type_badge_variant(@series.metric_type)}>
            {@series.metric_type || "—"}
          </.ui_badge>
          <span>{otlp_kind_label(@series.kind)}</span>
          <span>temporality: {otlp_temporality_label(@series)}</span>
          <span>{@series.point_count} pts</span>
        </div>
      </div>

      <div class="flex items-center gap-3">
        <%= case @series.kind do %>
          <% :rate -> %>
            <span class="text-xs text-sr-muted">current rate</span>
            <span class="text-sm font-mono font-semibold">
              {format_otlp_rate(@series.current_rate)}
            </span>
            <.sparkline :if={length(@series.rates) >= 3} data={@series.rates} />
          <% :delta_sum -> %>
            <span class="text-xs text-sr-muted">sum over window</span>
            <span class="text-sm font-mono font-semibold">
              {format_series_number(@series.window_sum)}{otlp_unit_suffix(@series.unit)}
            </span>
            <.sparkline :if={length(@series.values) >= 3} data={@series.values} />
          <% :gauge -> %>
            <span class="text-xs text-sr-muted">last value</span>
            <span class="text-sm font-mono font-semibold">
              {format_series_number(@series.last_value)}{otlp_unit_suffix(@series.unit)}
            </span>
            <.sparkline :if={length(@series.values) >= 3} data={@series.values} />
          <% :histogram -> %>
            <span class="text-xs text-sr-muted">histogram</span>
            <span class="text-sm font-mono font-semibold">
              count {format_series_number(@series.histogram_count)} · sum {format_series_number(
                @series.histogram_sum
              )}
            </span>
          <% _ -> %>
            <span class="text-sr-ink/30">—</span>
        <% end %>
      </div>
    </div>
    """
  end

  attr(:data, :list, required: true)

  defp sparkline(assigns) do
    data = Enum.map(assigns.data, &Panel.to_number/1)
    first_val = List.first(data) || 0
    last_val = List.last(data) || 0
    tone = if last_val > first_val * 1.1, do: "warning", else: "info"

    assigns = assigns |> assign(:values, data) |> assign(:tone, tone)

    ~H"""
    <ServiceRadarUI.Charts.sparkline values={@values} tone={@tone} class="h-6 w-20" />
    """
  end

  defp otlp_metric_href(srql, _limit, name) do
    ObservabilityPaths.path("metrics", %{
      q: Map.get(srql, :query, ""),
      mview: "points",
      metric: name
    })
  end

  defp otlp_type_badge_variant(type) do
    case type do
      "histogram" -> "info"
      "gauge" -> "success"
      "sum" -> "primary"
      _ -> "ghost"
    end
  end

  defp otlp_kind_label(:rate), do: "rate (cumulative counter)"
  defp otlp_kind_label(:delta_sum), do: "delta sum"
  defp otlp_kind_label(:gauge), do: "gauge"
  defp otlp_kind_label(:histogram), do: "histogram"
  defp otlp_kind_label(_), do: "—"

  # Temporality is labeled from the stored field — no hardcoded assumption
  # once real point data is available.
  defp otlp_temporality_label(%{temporality: temporality}) when is_binary(temporality) and temporality != "",
    do: temporality

  defp otlp_temporality_label(_), do: "—"

  defp format_otlp_rate(rate) when is_number(rate), do: "#{format_series_number(rate)}/s"
  defp format_otlp_rate(_), do: "—"

  defp otlp_unit_suffix(unit) when is_binary(unit) and unit not in ["", "1"], do: " #{unit}"
  defp otlp_unit_suffix(_), do: ""

  defp format_series_number(value) when is_integer(value), do: Integer.to_string(value)

  defp format_series_number(value) when is_float(value) do
    cond do
      value == trunc(value) -> Integer.to_string(trunc(value))
      abs(value) >= 100 -> :erlang.float_to_binary(value, decimals: 1)
      abs(value) >= 1 -> :erlang.float_to_binary(value, decimals: 2)
      true -> :erlang.float_to_binary(value, decimals: 4)
    end
  end

  defp format_series_number(_), do: "—"
end
