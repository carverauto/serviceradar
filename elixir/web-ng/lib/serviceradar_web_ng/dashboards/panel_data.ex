defmodule ServiceRadarWebNG.Dashboards.PanelData do
  @moduledoc """
  What a dashboard panel shows for the rows its query returned.

  The web draws panels from these modules and the mobile API sends the same
  results, so a panel reads the same everywhere. Nothing here runs a query.
  """

  alias ServiceRadarWebNG.Dashboards.PanelData.Chart
  alias ServiceRadarWebNG.Dashboards.PanelData.Forecast
  alias ServiceRadarWebNG.Dashboards.PanelData.Gauge
  alias ServiceRadarWebNG.Dashboards.PanelData.KpiGrid
  alias ServiceRadarWebNG.Dashboards.PanelData.Pivot
  alias ServiceRadarWebNG.Dashboards.PanelData.Stat
  alias ServiceRadarWebNG.Dashboards.PanelData.StatusList
  alias ServiceRadarWebNG.Dashboards.PanelData.Table

  # The most a client is sent. Each row of the query can add a row and a column.
  @pivot_limits [max_rows: 100, max_columns: 50]

  @type kind ::
          :value
          | :gauge
          | :availability
          | :forecast
          | :series
          | :categories
          | :status_list
          | :pivot
          | :kpi_grid
          | :table

  @doc """
  The kind of data in `panel` and the data itself. `trend` is the answer of the
  panel's trend query, or nil. A panel type this version does not know is a table.
  """
  @spec build(map(), %{rows: [map()], fields: [map()]}, term()) :: {kind(), map()}
  def build(panel, %{rows: rows, fields: fields}, trend \\ nil) do
    case to_string(panel.visual_type) do
      type when type in ["stat", "count"] ->
        {:value, panel |> Stat.build(rows, fields) |> Map.put(:trend, Stat.trend_points(trend))}

      "gauge" ->
        {:gauge, panel |> Gauge.build(rows, fields) |> Map.put(:trend, Stat.trend_points(trend))}

      "availability" ->
        {:availability, panel |> Gauge.build(rows, fields) |> Map.put(:trend, Stat.trend_points(trend))}

      type when type in ["line", "area", "bar", "category"] ->
        chart(panel, rows, fields)

      "status_list" ->
        {:status_list, StatusList.build(panel, rows, fields)}

      "pivot" ->
        {:pivot, Pivot.build(panel, rows, fields, @pivot_limits)}

      "kpi_grid" ->
        {:kpi_grid, KpiGrid.build(panel, rows, fields)}

      _table ->
        {:table, Table.build(panel, rows, fields)}
    end
  end

  defp chart(panel, rows, fields) do
    if Forecast.panel?(panel, fields) do
      {:forecast, Forecast.build(panel, rows, fields)}
    else
      chart = Chart.build(panel, rows, fields)
      {if(chart.time_axis?, do: :series, else: :categories), chart}
    end
  end
end
