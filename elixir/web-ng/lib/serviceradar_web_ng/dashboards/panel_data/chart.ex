defmodule ServiceRadarWebNG.Dashboards.PanelData.Chart do
  @moduledoc "The points of a line, area, bar or category panel."

  alias ServiceRadarWebNG.Dashboards.PanelData.Fields
  alias ServiceRadarWebNG.Dashboards.PanelData.Values

  @max_points 250
  @time_names ~w(timestamp created_at observed_at)

  @type point :: %{name: String.t(), value: float() | nil, value_text: String.t()}

  @spec build(map(), [map()], [map()]) :: map()
  def build(panel, rows, fields) do
    style = to_string(panel.visual_type)
    {shown, hidden} = Enum.split(rows, @max_points)
    value_field = value_field(panel, fields)
    name_field = name_field(style, panel, fields)
    name_type = Fields.type_for(fields, name_field)
    points = points(shown, value_field, name_field)

    %{
      style: style,
      name: Fields.humanize(value_field),
      name_type: name_type,
      unit: Fields.display(panel, "unit", nil),
      points: points,
      time_axis?: style in ["line", "area"] and (points == [] or Enum.any?(points, &Values.instant(&1.name))),
      truncated?: hidden != []
    }
  end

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

  defp points(rows, value_field, name_field) do
    for {row, number} <- Enum.with_index(rows, 1), {:ok, value} <- [Values.sample(row, value_field)] do
      name = Map.get(row, name_field)

      %{
        name: if(name in [nil, ""], do: "Row #{number}", else: category(name, name_field)),
        value: value,
        value_text: Values.label(value)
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
