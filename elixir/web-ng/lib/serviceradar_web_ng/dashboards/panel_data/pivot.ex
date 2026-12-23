defmodule ServiceRadarWebNG.Dashboards.PanelData.Pivot do
  @moduledoc "The cross table of a pivot panel."

  alias ServiceRadarWebNG.Dashboards.PanelData.Fields
  alias ServiceRadarWebNG.Dashboards.PanelData.Stat
  alias ServiceRadarWebNG.Dashboards.PanelData.Values

  @doc """
  The table for `rows`. `:max_rows` and `:max_columns` leave out what does not
  fit; the total of a row still counts every column. A cell or total without a
  value is nil, except under a count.
  """
  @spec build(map(), [map()], [map()], keyword()) :: map()
  def build(panel, rows, fields, limits \\ []) do
    binding = Map.get(panel, :data_binding) || %{}
    first_string = Fields.first_of_type(fields, :string)
    row_field = binding["row_field"] || first_string
    column_field = binding["column_field"] || Fields.status(fields) || first_string
    value_field = binding["value_field"] || Fields.first_of_type(fields, :number)
    grouped = Enum.reduce(rows, %{}, &add(&1, &2, row_field, column_field, value_field))
    {groups, more_rows?} = grouped |> Enum.sort_by(fn {key, _row} -> key end) |> shown(limits[:max_rows])
    {columns, more_columns?} = grouped |> columns() |> shown(limits[:max_columns])

    %{
      row_label: Fields.humanize(row_field || "row"),
      row_type: Fields.type_for(fields, row_field),
      column_type: Fields.type_for(fields, column_field),
      columns: columns,
      rows: rows(groups, columns, binding["aggregate"] || "sum"),
      truncated?: more_rows? or more_columns?
    }
  end

  defp shown(entries, nil), do: {entries, false}

  defp shown(entries, limit) do
    {shown, hidden} = Enum.split(entries, limit)
    {shown, hidden != []}
  end

  defp columns(grouped) do
    grouped
    |> Map.values()
    |> Enum.reduce(%{}, fn row, columns -> Map.merge(row.columns, columns) end)
    |> Enum.sort_by(fn {key, _column} -> key end)
    |> Enum.with_index(fn {key, column}, index -> %{key: key, value: column.value, index: index} end)
  end

  defp rows(groups, columns, aggregate) do
    Enum.with_index(groups, fn {_key, row}, index ->
      values =
        Map.new(columns, fn %{key: key} ->
          {key, Stat.combine(get_in(row, [:columns, key, :values]) || [], aggregate)}
        end)

      cells = for {_key, column} <- row.columns, do: Stat.combine(column.values, aggregate)

      %{value: row.value, index: index, values: values, total: Stat.combine(cells, "sum")}
    end)
  end

  defp add(row, grouped, row_field, column_field, value_field) do
    row_value = Map.get(row, row_field)
    column_value = Map.get(row, column_field)
    column_key = Values.format(column_value)
    value = Values.numeric(Map.get(row, value_field))

    entry = Map.get(grouped, Values.format(row_value), %{value: row_value, columns: %{}})
    column = Map.get(entry.columns, column_key, %{value: column_value, values: []})
    column = %{column | values: [value | column.values]}

    Map.put(grouped, Values.format(row_value), %{entry | columns: Map.put(entry.columns, column_key, column)})
  end
end
