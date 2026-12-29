defmodule ServiceRadar.Monitoring.AlertGenerator.Attributes do
  @moduledoc false

  def build_metadata(opts) do
    details = Keyword.get(opts, :details, %{})

    base_metadata =
      %{}
      |> maybe_put("gateway_id", Keyword.get(opts, :gateway_id))
      |> maybe_put("partition", Keyword.get(opts, :partition))
      |> maybe_put("ip", Keyword.get(opts, :ip))
      |> maybe_put("error", Keyword.get(opts, :error))
      |> maybe_put("last_seen_at", format_datetime(Keyword.get(opts, :last_seen_at)))

    Map.merge(base_metadata, details)
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, to_string(value))

  defp format_datetime(nil), do: nil
  defp format_datetime(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp format_datetime(other), do: to_string(other)

  def alert_disabled?(false), do: true
  def alert_disabled?(%{"enabled" => false}), do: true
  def alert_disabled?(_), do: false

  def alert_severity(event, alert_config) do
    override =
      override_string(alert_config, "severity") ||
        override_atom(alert_config, "severity")

    case override do
      nil -> severity_from_event(event)
      value -> normalize_severity(value)
    end
  end

  defp severity_from_event(event) do
    case Map.get(event, :severity_id) do
      id when is_number(id) -> severity_for_id(id)
      _ -> :warning
    end
  end

  defp severity_for_id(id) when id >= 6, do: :emergency
  defp severity_for_id(id) when id >= 5, do: :critical
  defp severity_for_id(id) when id >= 4, do: :critical
  defp severity_for_id(id) when id >= 3, do: :warning
  defp severity_for_id(id) when id >= 1, do: :info
  defp severity_for_id(_), do: :warning

  defp normalize_severity(value) when is_atom(value), do: value

  defp normalize_severity(value) when is_binary(value) do
    case String.downcase(value) do
      "emergency" -> :emergency
      "critical" -> :critical
      "high" -> :critical
      "warning" -> :warning
      "warn" -> :warning
      "info" -> :info
      _ -> :warning
    end
  end

  def event_alert_metadata(event, alert_config) do
    base =
      %{}
      |> maybe_put("event_id", event_id_string(event))
      |> maybe_put("event_time", format_datetime(Map.get(event, :time)))
      |> maybe_put("log_name", Map.get(event, :log_name))
      |> maybe_put("log_provider", Map.get(event, :log_provider))
      |> maybe_put("severity", Map.get(event, :severity))

    alert_config
    |> override_map("metadata")
    |> case do
      %{} = override -> Map.merge(base, override)
      _ -> base
    end
  end

  def event_id_string(event) do
    case Map.get(event, :id) do
      nil -> nil
      <<_::128>> = bin -> Ecto.UUID.load!(bin)
      id -> to_string(id)
    end
  end

  def override_string(config, key) do
    case override_map(config, key) do
      value when is_binary(value) and value != "" -> value
      _ -> nil
    end
  end

  defp override_atom(config, key) do
    case override_map(config, key) do
      value when is_atom(value) -> value
      _ -> nil
    end
  end

  defp override_map(config, key) when is_map(config) do
    Map.get(config, key) || Map.get(config, atom_key(key))
  end

  defp override_map(_, _), do: nil

  defp atom_key("title"), do: :title
  defp atom_key("description"), do: :description
  defp atom_key("severity"), do: :severity
  defp atom_key("metadata"), do: :metadata
  defp atom_key(_), do: nil
end
