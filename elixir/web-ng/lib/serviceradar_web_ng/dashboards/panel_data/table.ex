defmodule ServiceRadarWebNG.Dashboards.PanelData.Table do
  @moduledoc "The columns and rows of a table panel."

  alias ServiceRadarWebNG.Dashboards.PanelData.Fields
  alias ServiceRadarWebNG.Dashboards.PanelData.Thresholds
  alias ServiceRadarWebNG.Dashboards.PanelData.Values

  @max_rows 100

  @type column :: %{
          key: String.t(),
          field: String.t(),
          path: String.t() | nil,
          label: String.t(),
          unit: String.t() | nil,
          thresholds: map() | list() | nil,
          renderer: String.t(),
          type: atom()
        }

  @spec build(map(), [map()], [map()]) :: %{
          columns: [column()],
          rows: [map()],
          truncated?: boolean(),
          row_severities: [[String.t() | nil]] | nil,
          row_details: [map()] | nil
        }
  def build(panel, rows, fields) do
    {rows, truncated?} = shown(rows)
    columns = columns(panel, fields)
    sheet = (Map.get(panel, :display_config) || %{})["sheet"]

    %{
      columns: columns,
      rows: rows,
      truncated?: truncated?,
      row_severities: row_severities(rows, columns),
      row_details: row_details(rows, columns, sheet)
    }
  end

  @doc "The rows a table has room for, and whether there are more."
  @spec shown([map()]) :: {[map()], boolean()}
  def shown(rows) do
    {shown, hidden} = Enum.split(rows, @max_rows)
    {shown, hidden != []}
  end

  @doc "The value of `column` in `row`."
  @spec cell(map(), column()) :: term()
  def cell(row, %{field: field, path: path}) do
    value = Map.get(row, field)
    if is_binary(path) and path != "", do: at_path(value, path), else: value
  end

  defp at_path(value, path) when is_map(value) do
    path
    |> String.split(".", trim: true)
    |> Enum.reduce(value, fn
      key, map when is_map(map) and not is_struct(map) -> Map.get(map, key)
      _key, _value -> nil
    end)
  end

  defp at_path(value, _path), do: value

  defp columns(panel, fields) do
    case configured_columns(panel, fields) do
      [] -> Enum.map(fields, &field_column/1)
      columns -> columns
    end
  end

  defp configured_columns(panel, fields) do
    configured = (Map.get(panel, :display_config) || %{})["table_columns"] || []

    for column <- configured,
        is_map(column) and column["visible"] != false,
        field = column["field"] || column[:field] do
      path = column["path"] || column[:path]

      %{
        key: Enum.join([field | List.wrap(path)], "."),
        field: field,
        path: path,
        label: column["label"] || Fields.humanize(field),
        unit: blank_to_nil(column["unit"] || column[:unit]),
        thresholds: column["thresholds"] || column[:thresholds],
        renderer: column["renderer"] || "text",
        type: Fields.type_for(fields, field)
      }
    end
  end

  defp field_column(field) do
    name = Fields.name(field)

    %{
      key: name,
      field: name,
      path: nil,
      label: Fields.humanize(name),
      unit: nil,
      thresholds: nil,
      renderer: default_renderer(Fields.type(field), name, sample(field)),
      type: Fields.type(field)
    }
  end

  defp row_severities(rows, columns) do
    if Enum.any?(columns, &(not is_nil(&1.thresholds))) do
      Enum.map(rows, fn row ->
        Enum.map(columns, fn col ->
          if col.thresholds do
            row |> cell(col) |> Values.numeric() |> Thresholds.severity(col.thresholds)
          end
        end)
      end)
    end
  end

  defp row_details(rows, columns, %{"title_field" => title_field} = sheet)
       when is_binary(title_field) and title_field != "" do
    col_labels = Map.new(columns, &{&1.field, &1.label})
    fields = List.wrap(sheet["fields"])
    link_spec = sheet["link"]

    Enum.map(rows, fn row ->
      %{
        title: row |> Map.get(title_field) |> Values.format(),
        fields:
          for field <- fields do
            %{
              label: Map.get(col_labels, field) || Fields.humanize(field),
              value: row |> Map.get(field) |> Values.format()
            }
          end,
        link: detail_link(row, link_spec)
      }
    end)
  end

  defp row_details(_rows, _columns, _sheet), do: nil

  defp detail_link(row, %{"type" => type, "field" => field}) when is_binary(type) and is_binary(field) do
    case Map.get(row, field) do
      id when id not in [nil, ""] -> %{type: type, id: to_string(id)}
      _ -> nil
    end
  end

  defp detail_link(_row, _link_spec), do: nil

  defp blank_to_nil(value) when value in [nil, ""], do: nil
  defp blank_to_nil(value), do: to_string(value)

  defp sample(field) when is_map(field), do: Map.get(field, :sample) || Map.get(field, "sample")
  defp sample(_field), do: nil

  defp default_renderer(:boolean, _name, _sample), do: "boolean_icon"
  defp default_renderer(_type, name, _sample) when name in ~w(status state health availability), do: "status"
  defp default_renderer(_type, _name, sample) when is_map(sample) or is_list(sample), do: "json_summary"
  defp default_renderer(_type, _name, _sample), do: "text"
end
