defmodule ServiceRadarWebNG.Dashboards.PanelData.Stat do
  @moduledoc "The number, label and trend of a stat or count panel."

  alias ServiceRadarWebNG.Dashboards.PanelData.Fields
  alias ServiceRadarWebNG.Dashboards.PanelData.Thresholds
  alias ServiceRadarWebNG.Dashboards.PanelData.Values

  @time_names ~w(time timestamp bucket time_bucket bucket_start bucket_end)
  # Larger epochs are in milliseconds.
  @largest_epoch_seconds 100_000_000_000

  @type stat :: %{
          value: number() | nil,
          text: String.t(),
          label: String.t(),
          unit: String.t(),
          severity: String.t() | nil
        }

  @spec build(map(), [map()], [map()]) :: stat()
  def build(panel, rows, fields) do
    value = value(rows, panel)
    thresholds = (Map.get(panel, :display_config) || %{})["thresholds"]

    %{
      value: value,
      text: if(is_nil(value), do: Values.label(nil), else: Values.format(value)),
      label: Fields.display(panel, "label", panel.title || Fields.first_of_type(fields, :number) || "value"),
      unit: Fields.display(panel, "unit", ""),
      severity: Thresholds.severity(value, thresholds)
    }
  end

  defp value(rows, panel) do
    field = Fields.bound(panel, ["value_field"])
    values = Enum.map(rows, &Values.numeric(Map.get(&1, field)))

    cond do
      is_nil(field) -> first_number(rows)
      aggregate(panel) == "count" -> length(rows)
      true -> combine(values, aggregate(panel))
    end
  end

  defp first_number(rows) do
    Enum.find_value(rows, fn row -> row |> Map.values() |> Enum.find_value(&Values.numeric/1) end)
  end

  @doc "How a stat or count panel combines its values."
  @spec aggregate(map()) :: String.t()
  def aggregate(panel) do
    (Map.get(panel, :data_binding) || %{})["aggregate"] || default_aggregate(panel)
  end

  defp default_aggregate(%{visual_type: type}) when type in [:count, "count"], do: "count"
  defp default_aggregate(_panel), do: "sum"

  @doc """
  Combines `values` with one of the aggregates a panel offers. A count counts
  every value, nil included. The other aggregates leave out nil, and are nil
  when no value is left.
  """
  @spec combine([number() | nil], String.t()) :: number() | nil
  def combine(values, "count"), do: length(values)

  def combine(values, aggregate) do
    case Enum.reject(values, &is_nil/1) do
      [] -> nil
      present -> reduce(present, aggregate)
    end
  end

  defp reduce(values, "avg"), do: Enum.sum(values) / length(values)
  defp reduce(values, "max"), do: Enum.max(values)
  defp reduce(values, "min"), do: Enum.min(values)
  defp reduce(values, _sum), do: Enum.sum(values)

  @doc """
  Compares the first and last value of a trend query's answer. Nil when there is
  no trend query, it failed, or it has no numbers.
  """
  @spec trend_summary(term(), map()) :: map() | nil
  def trend_summary(trend, panel) do
    values = for {_time, value} <- trend_samples(trend), value, do: value

    case values do
      [] ->
        nil

      [single] ->
        %{
          "text" => Values.format(single),
          "delta" => 0,
          "percent_delta" => nil,
          "direction" => "flat",
          "label" => period_label(panel)
        }

      [first | rest] ->
        last = List.last(rest)
        delta = last - first

        %{
          "text" => "#{Values.format(first)} -> #{Values.format(last)} (#{signed(delta, &Values.format/1)})",
          "delta" => delta,
          "percent_delta" => if(first != 0, do: delta / first * 100),
          "direction" => direction(delta),
          "label" => period_label(panel)
        }
    end
  end

  @doc "The one line that describes a trend summary."
  @spec trend_text(map()) :: String.t()
  def trend_text(%{"percent_delta" => percent, "label" => label, "text" => text}) when is_number(percent) do
    "#{signed(percent, &"#{:erlang.float_to_binary(&1, decimals: 1)}%")} #{label} (#{text})"
  end

  def trend_text(%{"label" => label, "text" => text}), do: "#{text} #{label}"

  @doc "The trend as `{instant, value}` points, oldest first, or nil when it has none."
  @spec trend_points(term()) :: [{String.t(), number() | nil}] | nil
  def trend_points(trend) do
    points = for {time, value} <- trend_samples(trend), instant = trend_instant(time), do: {instant, value}
    if points != [], do: points
  end

  defp trend_samples({:ok, %{rows: rows, fields: fields}}) do
    value_field = trend_value_field(fields)
    time_field = trend_time_field(fields)
    rows = if time_field, do: Enum.sort_by(rows, &Values.time_order(Map.get(&1, time_field))), else: rows

    Enum.map(rows, &{Map.get(&1, time_field), Values.numeric(Map.get(&1, value_field))})
  end

  defp trend_samples(_trend), do: []

  defp trend_time_field(fields) do
    candidates = Enum.filter(fields, &(Fields.type(&1) in [:number, :integer, :datetime, :string]))
    Fields.first_of_type(fields, :datetime) || Fields.first_named(candidates, @time_names)
  end

  defp trend_value_field(fields) do
    fields |> Enum.reject(&(Fields.name(&1) in @time_names)) |> Fields.first_of_type(:number) ||
      Fields.first_of_type(fields, :number)
  end

  defp trend_instant(time) when is_number(time) do
    unit = if abs(time) > @largest_epoch_seconds, do: :millisecond, else: :second

    case time |> trunc() |> DateTime.from_unix(unit) do
      {:ok, datetime} -> Values.instant(datetime)
      {:error, _reason} -> nil
    end
  end

  defp trend_instant(time), do: Values.instant(time)

  defp signed(value, format) when value >= 0, do: "+" <> format.(value)
  defp signed(value, format), do: format.(value)

  defp direction(delta) when delta > 0, do: "up"
  defp direction(delta) when delta < 0, do: "down"
  defp direction(_delta), do: "flat"

  defp period_label(panel) do
    case lookback_days(Map.get(panel, :visual_config) || %{}) do
      1 -> "Compared to yesterday"
      days -> "Compared to #{days} days ago"
    end
  end

  defp lookback_days(config) do
    days =
      case config["trend_lookback_days"] || config[:trend_lookback_days] do
        days when is_integer(days) -> days
        days when is_binary(days) -> parse_days(days)
        _ -> 30
      end

    days |> max(1) |> min(365)
  end

  defp parse_days(text) do
    case Integer.parse(String.trim(text)) do
      {days, ""} -> days
      _ -> 30
    end
  end
end
