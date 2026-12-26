defmodule ServiceRadarWebNG.Dashboards.PanelData.Chart do
  @moduledoc "The points of a line, area, bar or category panel."

  alias ServiceRadarWebNG.Dashboards.PanelData.Fields
  alias ServiceRadarWebNG.Dashboards.PanelData.Thresholds
  alias ServiceRadarWebNG.Dashboards.PanelData.Values

  @max_points 250
  @max_series 6
  @time_names ~w(timestamp created_at observed_at)

  @type point :: %{
          name: String.t(),
          value: float() | nil,
          value_text: String.t(),
          severity: String.t() | nil
        }

  @spec build(map(), [map()], [map()]) :: map()
  def build(panel, rows, fields) do
    style = to_string(panel.visual_type)
    {shown, hidden} = Enum.split(rows, @max_points)
    name_field = name_field(style, panel, fields)
    name_type = Fields.type_for(fields, name_field)
    raw_thresholds = (Map.get(panel, :display_config) || %{})["thresholds"]
    series_fields = multi_series_fields(panel, style)

    if series_fields == [] do
      value_field = value_field(panel, fields)
      point_thresholds = if style in ["bar", "category"], do: raw_thresholds
      points = points(shown, value_field, name_field, point_thresholds)

      %{
        style: style,
        name: Fields.humanize(value_field),
        name_type: name_type,
        unit: Fields.display(panel, "unit", nil),
        points: points,
        thresholds: if(style in ["line", "area"], do: Thresholds.lines(raw_thresholds), else: []),
        time_axis?: style in ["line", "area"] and Enum.all?(points, &Values.instant(&1.name)),
        truncated?: hidden != []
      }
    else
      time_field = time_field(panel, fields)

      multi =
        Enum.map(series_fields, fn entry ->
          field = entry["field"] || entry[:field]

          %{
            name: entry["label"] || entry[:label] || Fields.humanize(field),
            points: time_points(shown, field, time_field)
          }
        end)

      first_points =
        case multi do
          [first | _] -> first.points
          [] -> []
        end

      %{
        style: style,
        name: Fields.humanize(value_field(panel, fields)),
        name_type: Fields.type_for(fields, time_field),
        unit: Fields.display(panel, "unit", nil),
        points: first_points,
        multi_series: multi,
        thresholds: Thresholds.lines(raw_thresholds),
        time_axis?: true,
        truncated?: hidden != []
      }
    end
  end

  defp multi_series_fields(panel, style) when style in ["line", "area"] do
    case (Map.get(panel, :data_binding) || %{})["series_fields"] do
      items when is_list(items) ->
        items
        |> Enum.filter(&(is_map(&1) and is_binary(&1["field"] || &1[:field]) and (&1["field"] || &1[:field]) != ""))
        |> Enum.take(@max_series)

      _ ->
        []
    end
  end

  defp multi_series_fields(_panel, _style), do: []

  def value_field(panel, fields) do
    Fields.bound(panel, ["value_field", "numerator_field"]) || Fields.first_of_type(fields, :number)
  end

  def label_field(panel, fields) do
    Fields.bound(panel, ["label_field", "row_field"]) || Fields.first_of_type(fields, :string)
  end

  defp name_field(style, panel, fields) when style in ["line", "area"] do
    time_field(panel, fields) || label_field(panel, fields)
  end

  defp name_field(_style, panel, fields), do: label_field(panel, fields) || time_field(panel, fields)

  defp time_field(panel, fields) do
    Fields.bound(panel, ["time_field", "timestamp_field"]) || Fields.first_of_type(fields, :datetime) ||
      Fields.first_named(fields, @time_names)
  end

  defp points(rows, value_field, name_field, thresholds) do
    for {row, number} <- Enum.with_index(rows, 1), {:ok, value} <- [Values.sample(row, value_field)] do
      name = Map.get(row, name_field)

      %{
        name: if(name in [nil, ""], do: "Row #{number}", else: category(name, name_field)),
        value: value,
        value_text: Values.label(value),
        severity: Thresholds.severity(value, thresholds)
      }
    end
  end

  defp time_points(rows, value_field, time_field) do
    for row <- rows, Values.instant(Map.get(row, time_field)) do
      value =
        case Values.sample(row, value_field) do
          {:ok, value} -> value
          :error -> nil
        end

      %{
        name: Map.get(row, time_field),
        value: value,
        value_text: Values.label(value),
        severity: nil
      }
    end
  end

  @doc "The text of a category; true and false of an availability field become words."
  @spec category(term(), String.t() | nil) :: String.t()
  def category(value, field) do
    case {Fields.availability?(field), available(value)} do
      {true, true} -> "Available"
      {true, false} -> "Unavailable"
      _ -> Values.label(value)
    end
  end

  @doc "Whether an availability value says available; nil when it says neither."
  @spec available(term()) :: boolean() | nil
  def available(value) when value in [true, "true"], do: true
  def available(value) when value in [false, "false"], do: false
  def available(_value), do: nil
end
