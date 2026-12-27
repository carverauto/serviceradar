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
  alias ServiceRadarWebNGWeb.Api.MobileMapJSON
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

  @doc "The answer for the map panel stored as `stored`, whose layers are loaded one by one."
  @spec map(map(), map(), DateTime.t()) :: map()
  def map(panel, stored, generated_at) do
    %{
      panel_id: panel.id,
      type: "map",
      generated_at: Values.instant(generated_at),
      data: MobileMapJSON.data(stored),
      error: nil
    }
  end

  @doc "Why a query failed. The reason can hold the query, so the app gets only a code and a fixed text."
  @spec error(term()) :: %{code: String.t(), message: String.t()}
  def error(reason) do
    code = if reason in [:forbidden, :starrocks_required], do: reason, else: :query_failed
    %{code: Atom.to_string(code), message: Map.fetch!(@errors, code)}
  end

  defp data(panel, preview, trend) do
    {kind, data} = PanelData.build(panel, preview, trend)
    data = data(kind, data)

    if Map.has_key?(data, :truncated) do
      Map.update!(data, :truncated, &(&1 or truncated?(panel, preview)))
    else
      data
    end
  end

  # The rows of a package frame come with the answer.
  defp truncated?(_panel, %{truncated: truncated?}), do: truncated?
  defp truncated?(panel, preview), do: length(preview.rows) >= RuntimeData.row_limit(panel)

  defp data(:value, stat) do
    %{
      kind: "value",
      value: Values.whole(stat.value),
      text: stat.text,
      unit: blank_to_nil(stat.unit),
      label: stat.label,
      severity: Map.get(stat, :severity),
      trend: trend(stat.trend)
    }
  end

  defp data(:kpi_grid, grid) do
    %{
      kind: "kpi_grid",
      items:
        Enum.map(grid.items, fn item ->
          %{
            label: item.label,
            value: Values.whole(item.value),
            text: item.text,
            unit: blank_to_nil(item.unit),
            severity: item.severity,
            caption: blank_to_nil(item.caption)
          }
        end)
    }
  end

  defp data(:gauge, gauge) do
    %{
      kind: "gauge",
      value: Values.whole(gauge.percent),
      min: 0,
      max: 100,
      text: gauge.text,
      unit: gauge.unit,
      label: gauge.label,
      severity: severity(gauge.tone),
      trend: trend(gauge.trend)
    }
  end

  defp data(:availability, gauge) do
    %{
      kind: "availability",
      ratio: gauge.percent && gauge.percent / 100,
      available: Values.whole(gauge.numerator),
      total: Values.whole(gauge.denominator),
      text: if(gauge.percent, do: gauge.text <> gauge.unit, else: gauge.text),
      label: gauge.label,
      severity: severity(gauge.tone),
      trend: trend(gauge.trend)
    }
  end

  defp data(:series, chart) do
    series_list =
      case chart[:multi_series] do
        [_ | _] = list ->
          Enum.map(list, fn entry -> %{name: entry.name, points: sort_points(entry.points)} end)

        _ ->
          [%{name: chart.name, points: sort_points(chart.points)}]
      end

    wire = series("#{chart.style}", chart.unit, series_list, chart.truncated?)

    case chart[:thresholds] do
      [_ | _] = lines ->
        Map.put(
          wire,
          :thresholds,
          Enum.map(lines, &%{value: Values.whole(&1.value), severity: &1.severity, label: &1.label})
        )

      _ ->
        wire
    end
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
          %{
            label: point.name,
            value: Values.whole(point.value),
            text: point.value_text,
            severity: Map.get(point, :severity)
          }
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
    columns =
      Enum.map(table.columns, fn col ->
        base = %{key: col.key, label: col.label, type: column_type(col, table.rows)}
        if col[:unit], do: Map.put(base, :unit, col.unit), else: base
      end)

    wire = %{
      kind: "table",
      columns: columns,
      rows: Enum.map(table.rows, fn row -> Enum.map(table.columns, &(row |> Table.cell(&1) |> cell(&1.type))) end),
      truncated: table.truncated?
    }

    wire = if table[:row_severities], do: Map.put(wire, :row_severities, table.row_severities), else: wire
    if table[:row_details], do: Map.put(wire, :row_details, table.row_details), else: wire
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

  defp sort_points(raw_points) do
    raw_points
    |> Enum.map(&{Values.instant(&1.name), &1.value})
    |> Enum.sort_by(fn {at, _value} -> Values.time_order(at) end)
    |> Enum.map(&point/1)
  end

  defp point({at, value}), do: [at, Values.whole(value)]

  defp trend(nil), do: nil
  defp trend(points), do: Enum.map(points, &point/1)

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
