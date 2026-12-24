defmodule ServiceRadarWebNG.Dashboards.PanelData.Forecast do
  @moduledoc "The lines of a capacity forecast, which a line or area panel draws for forecast rows."

  alias ServiceRadarWebNG.Dashboards.PanelData.Fields
  alias ServiceRadarWebNG.Dashboards.PanelData.Values

  @max_rows 250
  @required ~w(forecasted_at current_value projected_value horizon_ends_at)

  # Per value, the field names that can hold it, the preferred one first.
  @names %{
    forecasted_at: ~w(forecasted_at timestamp created_at),
    exhaustion_at: ~w(projected_exhaustion_at exhaustion_at),
    label: ~w(resource_label resource_key metric_name),
    status: ~w(status),
    current: ~w(current_value value),
    projected: ~w(projected_value forecast_value),
    lower: ~w(lower_bound),
    upper: ~w(upper_bound),
    threshold: ~w(exhaustion_threshold threshold)
  }

  @spec panel?(map(), [map()]) :: boolean()
  def panel?(panel, fields) do
    names = Enum.map(fields, &Fields.name/1)
    to_string(panel.visual_type) in ["line", "area"] and (forced?(panel) or @required -- names == [])
  end

  defp forced?(panel) do
    (Map.get(panel, :display_config) || %{})["capacity_forecast"] in [true, "true", "1", "capacity_forecast"]
  end

  @doc "The forecasts, oldest first."
  @spec build(map(), [map()], [map()]) :: map()
  def build(panel, rows, fields) do
    names = Enum.map(fields, &Fields.name/1)
    fields = Map.new(@names, fn {key, candidates} -> {key, Enum.find(candidates, &(&1 in names))} end)
    {shown, hidden} = Enum.split(rows, @max_rows)

    %{
      unit: Fields.display(panel, "unit", nil),
      rows: shown |> Enum.flat_map(&row(&1, fields)) |> Enum.sort_by(&Values.time_order(&1.forecasted_at)),
      truncated?: hidden != []
    }
  end

  defp row(row, fields) do
    forecasted_at = Map.get(row, fields.forecasted_at)
    current = Values.sample(row, fields.current)
    projected = Values.sample(row, fields.projected)

    if forecasted_at in [nil, ""] or (current == :error and projected == :error) do
      []
    else
      exhaustion_at = Map.get(row, fields.exhaustion_at)
      threshold = number(Values.sample(row, fields.threshold))

      [
        %{
          forecasted_at: Values.label(forecasted_at),
          exhaustion_at: if(exhaustion_at not in [nil, ""], do: Values.label(exhaustion_at)),
          label: Values.plain(Map.get(row, fields.label)),
          status: Values.plain(Map.get(row, fields.status)),
          current: number(current),
          current_text: Values.label(number(current)),
          projected: number(projected),
          projected_text: Values.label(number(projected)),
          lower: number(Values.sample(row, fields.lower)),
          upper: number(Values.sample(row, fields.upper)),
          threshold: threshold,
          threshold_text: Values.label(threshold)
        }
      ]
    end
  end

  defp number({:ok, value}), do: value
  defp number(:error), do: nil
end
