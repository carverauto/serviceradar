defmodule ServiceRadarWebNG.Dashboards.PanelData.Gauge do
  @moduledoc """
  The percentage of a gauge or availability panel.

  `numerator` and `denominator` are nil when the answer has no such number. A
  panel without a total field shows its value as a percentage of 100. Without
  a numerator, or with a total field whose value is missing, `percent` is nil
  and the texts show a dash, never a zero.
  """

  alias ServiceRadarWebNG.Dashboards.PanelData.Chart
  alias ServiceRadarWebNG.Dashboards.PanelData.Fields
  alias ServiceRadarWebNG.Dashboards.PanelData.Values

  @total_names ~w(total count denominator)
  @tones ~w(success warning error info primary)
  @percent_total 100

  @spec build(map(), [map()], [map()]) :: map()
  def build(panel, rows, fields) do
    value_field = Chart.value_field(panel, fields)
    total_field = Fields.bound(panel, ["denominator_field"]) || Fields.first_named(fields, @total_names)

    {numerator, denominator} =
      grouped_availability(rows, value_field, Chart.label_field(panel, fields)) ||
        first_row(rows, Fields.bound(panel, ["numerator_field"]) || value_field, total_field)

    value = sampled(numerator)
    total = if denominator == :none, do: @percent_total, else: sampled(denominator)
    percent = if value && total, do: percent(value, total)
    labels = labels(panel, value_field, total_field)

    %{
      percent: percent,
      text: if(percent, do: :erlang.float_to_binary(percent, decimals: 1), else: Values.label(nil)),
      unit: Fields.display(panel, "unit", "%"),
      label: Fields.display(panel, "label", panel.title || "Gauge"),
      tone: tone(panel, percent),
      numerator: value,
      denominator: if(denominator != :none, do: total),
      numerator_text: "#{Values.label(value)} #{labels.numerator}",
      denominator_text: "#{Values.label(total)} #{labels.denominator}",
      context: context(panel, value, total, labels.denominator)
    }
  end

  # Without a total field the value is already a percentage.
  defp first_row(rows, value_field, total_field) do
    row = List.first(rows) || %{}
    {Values.sample(row, value_field), if(total_field, do: Values.sample(row, total_field), else: :none)}
  end

  # Rows such as `is_available, count` add up to the available share.
  defp grouped_availability(rows, value_field, label_field) do
    samples =
      if value_field && Fields.availability?(label_field) do
        for row <- rows,
            available <- [Chart.available(Map.get(row, label_field))],
            not is_nil(available),
            {:ok, value} <- [Values.sample(row, value_field)],
            do: {available, value}
      else
        []
      end

    if samples != [] do
      available = for {true, value} <- samples, do: value
      {{:ok, known_sum(available)}, {:ok, samples |> Enum.map(&elem(&1, 1)) |> known_sum()}}
    end
  end

  # A sum with a missing part is missing.
  defp known_sum(values), do: if(nil in values, do: nil, else: Enum.sum(values))

  defp sampled({:ok, value}), do: value
  defp sampled(:error), do: nil

  defp percent(numerator, denominator) do
    share = if denominator > 0, do: numerator / denominator * 100, else: numerator * 1.0
    share |> max(0.0) |> min(100.0)
  end

  defp tone(_panel, nil), do: "primary"

  defp tone(panel, percent) do
    tone =
      panel
      |> thresholds()
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.reduce("primary", fn {at, tone}, current -> if percent >= at, do: tone, else: current end)

    if tone in @tones, do: tone, else: "primary"
  end

  defp thresholds(panel) do
    for %{} = threshold <- List.wrap((Map.get(panel, :display_config) || %{})["thresholds"]),
        at = Values.numeric(threshold["value"] || threshold["at"]) do
      {at, to_string(threshold["tone"] || threshold["level"] || "primary")}
    end
  end

  defp labels(panel, value_field, total_field) do
    availability? = to_string(panel.visual_type) == "availability"

    %{
      numerator:
        Fields.display(panel, "numerator_label", nil) || Fields.display(panel, "value_label", nil) ||
          if(availability?, do: "available", else: field_label(value_field, ~w(numerator value count), "current")),
      denominator:
        Fields.display(panel, "denominator_label", nil) || Fields.display(panel, "total_label", nil) ||
          if(availability?, do: "monitored", else: field_label(total_field, ~w(denominator total target), "target"))
    }
  end

  defp field_label(nil, _generic, fallback), do: fallback

  defp field_label(field, generic, fallback) do
    if String.downcase(field) in generic do
      fallback
    else
      words = field |> String.replace(~r/_id$/, "") |> String.replace("_", " ")
      Regex.replace(~r/\b\w/, words, &String.upcase/1)
    end
  end

  defp context(panel, numerator, denominator, denominator_label) do
    counts = "#{Values.label(numerator)} of #{Values.label(denominator)}"

    Fields.display(panel, "context_label", nil) ||
      if to_string(panel.visual_type) == "availability" do
        "#{counts} #{subject(panel, denominator)} available"
      else
        "#{counts} #{String.downcase(denominator_label)}"
      end
  end

  # "devices" for `in:devices`, or "device" when there is one.
  defp subject(panel, count) do
    source =
      Fields.display(panel, "entity_label", nil) || Fields.display(panel, "noun", nil) ||
        Map.get(panel, :srql_query) || ""

    singular =
      case Regex.run(~r/\bin:([a-zA-Z_][\w-]*)/, source, capture: :all_but_first) do
        [entity] -> singular(entity)
        nil -> "item"
      end

    if count == 1, do: singular, else: singular <> "s"
  end

  defp singular(entity) do
    if String.ends_with?(entity, "ies") do
      String.replace_suffix(entity, "ies", "y")
    else
      String.replace_suffix(entity, "s", "")
    end
  end
end
