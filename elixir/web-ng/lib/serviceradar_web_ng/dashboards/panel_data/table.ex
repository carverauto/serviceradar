defmodule ServiceRadarWebNG.Dashboards.PanelData.Table do
  @moduledoc "The columns and rows of a table panel."

  alias ServiceRadarWebNG.Dashboards.PanelData.Fields

  @max_rows 100

  @type column :: %{
          key: String.t(),
          field: String.t(),
          path: String.t() | nil,
          label: String.t(),
          renderer: String.t(),
          type: atom()
        }

  @spec build(map(), [map()], [map()]) :: %{columns: [column()], rows: [map()], truncated?: boolean()}
  def build(panel, rows, fields) do
    {rows, truncated?} = shown(rows)
    %{columns: columns(panel, fields), rows: rows, truncated?: truncated?}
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
      renderer: default_renderer(Fields.type(field), name, sample(field)),
      type: Fields.type(field)
    }
  end

  defp sample(field) when is_map(field), do: Map.get(field, :sample) || Map.get(field, "sample")
  defp sample(_field), do: nil

  defp default_renderer(:boolean, _name, _sample), do: "boolean_icon"
  defp default_renderer(_type, name, _sample) when name in ~w(status state health availability), do: "status"
  defp default_renderer(_type, _name, sample) when is_map(sample) or is_list(sample), do: "json_summary"
  defp default_renderer(_type, _name, _sample), do: "text"
end
