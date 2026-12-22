defmodule ServiceRadarWebNGWeb.Api.MobilePanelJSON do
  @moduledoc """
  The data of one dashboard panel that the mobile apps draw.

  `ServiceRadarWebNG.Dashboards.PanelData` decides what the panel shows, for the
  web as well. This module only gives it the wire shape: a value the app draws
  comes with the text it shows.
  """

  alias ServiceRadarWebNG.Dashboards.PanelData
  alias ServiceRadarWebNG.Dashboards.PanelData.Table
  alias ServiceRadarWebNG.Dashboards.PanelData.Values
  alias ServiceRadarWebNGWeb.AuthoredDashboardLive.RuntimeData

  @errors %{
    forbidden: "You do not have access to this data.",
    starrocks_required: "This panel needs the StarRocks warehouse, which this installation does not have.",
    query_failed: "The query of this panel failed."
  }

  # In the order the web draws them.
  @forecast_lines [
    current: "Current",
    projected: "Projected",
    upper: "Upper",
    lower: "Lower",
    threshold: "Threshold"
  ]

  @doc """
  The answer for `panel`. `result` is what its query returned and `trend` what
  its trend query returned, or nil.
  """
  @spec panel(map(), {:ok, map()} | {:error, term()}, term(), DateTime.t()) :: map()
  def panel(panel, result, trend, generated_at) do
    {data, error} =
      case result do
        {:ok, preview} -> {data(panel, preview, trend), nil}
        {:error, reason} -> {nil, error(reason)}
      end

    %{
      panel_id: panel.id,
      type: to_string(panel.visual_type),
      generated_at: Values.instant(generated_at),
      data: data,
      error: error
    }
  end

  # The reason can hold the query, so the app gets only a code and a fixed text.
  defp error(reason) do
    code = if reason in [:forbidden, :starrocks_required], do: reason, else: :query_failed
    %{code: Atom.to_string(code), message: Map.fetch!(@errors, code)}
  end

  defp data(panel, preview, trend) do
    {kind, data} = PanelData.build(panel, preview, trend)
    data = data(kind, data)

    if Map.has_key?(data, :truncated) do
      Map.update!(data, :truncated, &(&1 or length(preview.rows) >= RuntimeData.row_limit(panel)))
    else
      data
    end
  end

  defp data(:value, stat) do
    %{
      kind: "value",
      value: Values.whole(stat.value),
      text: if(stat.value, do: stat.text, else: Values.label(nil)),
      unit: blank_to_nil(stat.unit),
      label: stat.label,
      severity: nil,
      trend: stat.trend && Enum.map(stat.trend, &point/1)
    }
  end

  defp data(:gauge, gauge) do
    %{
      kind: "gauge",
      value: if(gauge.numerator, do: Values.whole(gauge.percent)),
      min: 0,
      max: 100,
      text: gauge_text(gauge),
      unit: gauge.unit,
      label: gauge.label,
      severity: severity(gauge.tone)
    }
  end

  defp data(:availability, gauge) do
    %{
      kind: "availability",
      ratio: if(gauge.numerator, do: gauge.percent / 100),
      available: Values.whole(gauge.numerator),
      total: Values.whole(gauge.denominator),
      text: if(gauge.numerator, do: gauge_text(gauge) <> gauge.unit, else: gauge_text(gauge)),
      label: gauge.label,
      severity: severity(gauge.tone)
    }
  end

  defp data(:series, chart) do
    points =
      chart.points
      |> Enum.flat_map(fn point -> if at = Values.instant(point.name), do: [{at, point.value}], else: [] end)
      |> Enum.sort_by(fn {at, _value} -> Values.time_order(at) end)

    series("#{chart.style}", chart.unit, [%{name: chart.name, points: Enum.map(points, &point/1)}], chart.truncated?)
  end

  defp data(:forecast, forecast) do
    lines =
      for {key, name} <- @forecast_lines, Enum.any?(forecast.rows, &Map.fetch!(&1, key)) do
        points = for row <- forecast.rows, at = Values.instant(row.forecasted_at), do: point({at, Map.fetch!(row, key)})
        %{name: name, points: points}
      end

    series("line", forecast.unit, lines, forecast.truncated?)
  end

  defp data(:categories, chart) do
    %{
      kind: "categories",
      unit: chart.unit,
      items:
        Enum.map(chart.points, fn point ->
          %{label: point.name, value: Values.whole(point.value), text: point.value_text, severity: nil}
        end),
      truncated: chart.truncated?
    }
  end

  defp data(:status_list, list) do
    %{
      kind: "status_list",
      items:
        Enum.map(list.items, fn item ->
          %{
            label: item.label,
            status: severity(item.tone),
            status_text: item.status_text,
            detail: item.detail
          }
        end),
      truncated: list.truncated?
    }
  end

  defp data(:table, table) do
    %{
      kind: "table",
      columns: Enum.map(table.columns, &%{key: &1.key, label: &1.label, type: column_type(&1, table.rows)}),
      rows: Enum.map(table.rows, fn row -> Enum.map(table.columns, &(row |> Table.cell(&1) |> cell(&1.type))) end),
      truncated: table.truncated?
    }
  end

  defp data(:pivot, pivot) do
    %{
      kind: "pivot",
      row_label: pivot.row_label,
      columns: Enum.map(pivot.columns, &Values.label(&1.value)) ++ ["Total"],
      rows:
        Enum.map(pivot.rows, fn row ->
          cells = Enum.map(pivot.columns, &Map.fetch!(row.values, &1.key)) ++ [row.total]
          %{label: Values.label(row.value), cells: Enum.map(cells, fn cell -> Values.whole(cell) end)}
        end),
      truncated: pivot.truncated?
    }
  end

  defp series(style, unit, series, truncated?) do
    %{kind: "series", style: style, unit: unit, series: series, truncated: truncated?}
  end

  defp point({at, value}), do: [at, Values.whole(value)]

  defp gauge_text(%{numerator: nil}), do: Values.label(nil)
  defp gauge_text(gauge), do: gauge.text

  defp cell(value, :datetime), do: Values.instant(value) || Values.plain(value)
  defp cell(value, _type), do: Values.plain(value)

  # A path reaches into an object, whose own type says nothing about the cell.
  defp column_type(%{path: path} = column, rows) when is_binary(path) and path != "" do
    case rows |> Enum.map(&Table.cell(&1, column)) |> Enum.find(&(not is_nil(&1))) do
      value when is_number(value) -> "number"
      value when is_boolean(value) -> "boolean"
      value when is_list(value) -> "array"
      value when is_map(value) -> "object"
      _ -> "string"
    end
  end

  defp column_type(%{type: type}, _rows) when type in [:number, :integer], do: "number"
  defp column_type(%{type: type}, _rows) when type in [:list, :array], do: "array"
  defp column_type(%{type: type}, _rows) when type in [:boolean, :datetime, :object], do: Atom.to_string(type)
  defp column_type(_column, _rows), do: "string"

  defp severity(tone) when tone in [:success, "success"], do: "ok"
  defp severity(tone) when tone in [:warning, "warning"], do: "warning"
  defp severity(tone) when tone in [:error, "error"], do: "critical"
  defp severity(:neutral), do: "unknown"
  defp severity(_tone), do: nil

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(text), do: text
end
