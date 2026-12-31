defmodule ServiceRadarWebNGWeb.AlertLive.Show.Groups do
  @moduledoc false

  alias ServiceRadarWebNGWeb.AlertLive.Show.Diagnostics
  alias ServiceRadarWebNGWeb.AlertLive.Show.Presentation
  alias ServiceRadarWebNGWeb.AnomalySeriesKey
  alias ServiceRadarWebNGWeb.Observability.AnomalyMetricQueries

  defp parse_group_key(nil), do: []
  defp parse_group_key(""), do: []

  defp parse_group_key(key) when is_binary(key) do
    key
    |> collect_group_pairs()
    |> Enum.map(fn {k, v} -> dimension_part(k, v) end)
  end

  defp parse_group_key(_), do: []

  defp collect_group_pairs(key) when is_binary(key) do
    key
    |> String.split("|")
    |> Enum.reduce([], fn part, acc ->
      case String.split(part, "=", parts: 2) do
        [k, v] when k != "" and v != "" ->
          [{k, v} | acc]

        [continuation] when continuation != "" ->
          case acc do
            [{k, v} | rest] -> [{k, v <> "|" <> continuation} | rest]
            _ -> acc
          end

        _ ->
          acc
      end
    end)
    |> Enum.reverse()
  end

  def group_dimension_parts(alert) when is_map(alert) do
    values = incident_group_values(alert)

    if map_size(values) > 0 do
      values
      |> Enum.sort_by(fn {key, _} -> to_string(key) end)
      |> Enum.flat_map(fn {key, value} ->
        case value do
          v when is_binary(v) and v != "" ->
            [dimension_part(to_string(key), v)]

          v when is_atom(v) and not is_nil(v) ->
            [dimension_part(to_string(key), Atom.to_string(v))]

          _ ->
            []
        end
      end)
    else
      parse_group_key(raw_group_key(alert))
    end
  end

  def group_dimension_parts(_), do: []

  defp dimension_part(key, value) do
    display =
      if String.contains?(key, "series_key") or String.starts_with?(value, "v2") do
        AnomalySeriesKey.display(value) || value
      else
        maybe_decode_hex(value)
      end

    %{
      key: key,
      label: Presentation.humanize_field(String.replace(key, ".", " ")),
      value: value,
      display: display
    }
  end

  def incident_group_values(alert) when is_map(alert) do
    metadata = Map.get(alert, "metadata") || %{}
    diagnostics = incident_diagnostics(alert)

    case Map.get(metadata, "incident_group_values") || Diagnostics.diagnostic_value(diagnostics, ["group_values"]) do
      %{} = values -> values
      _ -> %{}
    end
  end

  def incident_group_values(_), do: %{}

  def raw_group_key(alert) when is_map(alert) do
    metadata = Map.get(alert, "metadata") || %{}

    Map.get(metadata, "incident_group_key") ||
      Diagnostics.diagnostic_value(incident_diagnostics(alert), ["group_key"])
  end

  def raw_group_key(_), do: nil

  def series_key(alert) when is_map(alert) do
    values = incident_group_values(alert)

    Map.get(values, "anomaly.series_key") ||
      Map.get(values, "series_key") ||
      Diagnostics.diagnostic_value(incident_diagnostics(alert), ["group_values", "anomaly.series_key"])
  end

  def series_key(_), do: nil

  def alert_chart_context(alert) do
    with key when is_binary(key) <- series_key(alert),
         %{} = decoded <- AnomalySeriesKey.decode(key),
         {:ok, time} <- Presentation.parse_alert_datetime(alert["triggered_at"] || alert["timestamp"]) do
      series = finding_series(alert)
      group = incident_group_values(alert)
      device = first_present_text([alert["device_uid"], group["device"], series.identity])

      AnomalyMetricQueries.alert_context(decoded, %{
        device_uid: device,
        metric_name: series.metric,
        series_key: key,
        event_time: time,
        source_time: parsed_time_value(alert["event_time"] || get_in(alert, ["metadata", "event_time"])),
        event_id: alert["event_id"] || get_in(alert, ["metadata", "event_id"]),
        reporting_agent: alert["agent_uid"],
        severity: alert["severity"]
      })
    else
      _ -> nil
    end
  end

  def finding_series(alert) do
    key = series_key(alert)
    decoded = AnomalySeriesKey.decode(key)

    %{
      key: key,
      display: AnomalySeriesKey.display(key),
      metric: AnomalySeriesKey.component(decoded, "metric") || Map.get(alert, "metric_name"),
      identity: AnomalySeriesKey.component(decoded, "identity") || AnomalySeriesKey.component(decoded, "hint"),
      interface: anomaly_interface_label(decoded)
    }
  end

  defp anomaly_interface_label(decoded) do
    if_index = AnomalySeriesKey.component(decoded, "if_index")
    label = AnomalySeriesKey.tag(decoded, "label") || AnomalySeriesKey.tag(decoded, "if_name")

    cond do
      is_binary(label) and is_binary(if_index) -> "#{label} / ifIndex #{if_index}"
      is_binary(label) -> label
      is_binary(if_index) -> "ifIndex #{if_index}"
      true -> nil
    end
  end

  def stream_secondary(alert) when is_map(alert) do
    series = finding_series(alert)
    values = incident_group_values(alert)

    first_present_text([
      series.identity,
      Map.get(values, "hostname"),
      series.metric,
      Map.get(alert, "status"),
      Map.get(alert, "source_type")
    ]) || "—"
  end

  def stream_secondary(_), do: "—"

  defp first_present_text(values) do
    Enum.find_value(values, fn
      value when is_binary(value) ->
        value = String.trim(value)
        if value == "", do: nil, else: value

      _ ->
        nil
    end)
  end

  def parsed_time_value(value) do
    case Presentation.parse_alert_datetime(value) do
      {:ok, datetime} -> datetime
      _ -> value
    end
  end

  def group_part(parts, key) when is_list(parts) do
    Enum.find_value(parts, fn
      %{key: ^key, value: value} -> value
      _ -> nil
    end)
  end

  def group_part(_, _), do: nil

  def group_key_display(raw, parts) when is_list(parts) and parts != [] do
    parts
    |> Enum.take(4)
    |> Enum.map_join(" · ", & &1.display)
    |> then(fn s ->
      if is_binary(raw) and String.length(raw) > 80, do: s, else: s
    end)
  end

  def group_key_display(raw, _) when is_binary(raw), do: String.slice(raw, 0, 96)
  def group_key_display(_, _), do: nil

  defp maybe_decode_hex(value) when is_binary(value) do
    if rem(byte_size(value), 2) == 0 and String.match?(value, ~r/\A[0-9a-fA-F]+\z/) do
      case Base.decode16(value, case: :mixed) do
        {:ok, decoded} ->
          if String.printable?(decoded) and String.trim(decoded) != "", do: decoded, else: value

        :error ->
          value
      end
    else
      value
    end
  end

  def humanize_rule(nil), do: nil
  def humanize_rule(""), do: nil

  def humanize_rule(name) when is_binary(name) do
    name
    |> String.replace("_", " ")
    |> String.split()
    |> Enum.map_join(" ", &String.capitalize/1)
  end

  def humanize_rule(other), do: to_string(other)

  def stateful_incident?(alert) when is_map(alert) do
    metadata = Map.get(alert, "metadata") || %{}

    is_map(incident_diagnostics(alert)) and map_size(incident_diagnostics(alert)) > 0 and
      (Map.has_key?(metadata, "incident_rule_id") or Map.has_key?(metadata, "incident_diagnostics"))
  end

  def stateful_incident?(_), do: false

  def incident_diagnostics(alert) when is_map(alert) do
    metadata = Map.get(alert, "metadata") || %{}
    Diagnostics.diagnostic_value(metadata, ["incident_diagnostics"]) || %{}
  end

  def incident_diagnostics(_), do: %{}
end
