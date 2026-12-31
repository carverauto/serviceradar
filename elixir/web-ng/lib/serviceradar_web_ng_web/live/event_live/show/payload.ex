defmodule ServiceRadarWebNGWeb.EventLive.Show.Payload do
  @moduledoc false

  alias ServiceRadarWebNGWeb.EventLive.Show.Presentation

  def waf_event?(event) when is_map(event) do
    waf = waf_payload(event)
    signal = security_signal(event)

    Map.get(event, "log_name") == "security.waf.finding" or
      Map.get(signal, "kind") == "waf" or
      log_attribute(event, "event_type") == "waf.finding" or
      meaningful_map?(waf)
  end

  def falco_event?(event) when is_map(event) do
    signal = get_in(event, ["metadata", "security_signal"]) || %{}
    falco = falco_payload(event)

    Map.get(signal, "source") == "falco" or
      Map.get(signal, "kind") == "runtime" or
      (is_map(falco) and map_size(falco) > 0)
  end

  def falco_event?(_), do: false

  def anomaly_finding?(event) when is_map(event) do
    metadata = map_value(event, "metadata") || %{}

    nested_value(metadata, ["service_radar", "source_type"]) == "anomaly_detection" or
      nested_value(metadata, ["security_signal", "source"]) == "anomaly_detection" or
      nested_value(metadata, ["detection_finding", "type"]) == "anomaly" or
      map_value(event, "log_provider") == "anomaly_detection"
  end

  def anomaly_finding?(_), do: false

  def capacity_forecast_event?(event) when is_map(event) do
    metadata = map_value(event, "metadata") || %{}
    unmapped = map_value(event, "unmapped") || %{}

    map_value(metadata, "event_type") == "capacity_forecast" or
      map_value(unmapped, "event_type") == "capacity_forecast" or
      map_value(event, "log_provider") == "capacity_forecasting"
  end

  def capacity_forecast_event?(_), do: false

  def anomaly_detection_payload(event) when is_map(event) do
    metadata = map_value(event, "metadata") || %{}
    unmapped = map_value(event, "unmapped") || %{}

    map_value(metadata, "detection_finding") ||
      map_value(unmapped, "detection_finding") ||
      map_value(unmapped, "anomaly") ||
      %{}
  end

  def anomaly_detection_payload(_), do: %{}

  def capacity_forecast_payload(event) when is_map(event) do
    metadata = map_value(event, "metadata") || %{}
    unmapped = map_value(event, "unmapped") || %{}

    map_value(unmapped, "capacity_forecast") ||
      map_value(metadata, "capacity_forecast") ||
      %{}
  end

  def capacity_forecast_payload(_), do: %{}

  def falco_diagnostics(event) when is_map(event) do
    signal = get_in(event, ["metadata", "security_signal"]) || %{}
    falco = falco_payload(event)

    Map.get(signal, "diagnostics") ||
      Map.get(falco, "diagnostics") ||
      %{}
  end

  def falco_diagnostics(_), do: %{}

  defp falco_payload(event) when is_map(event) do
    unmapped = nested_map(event, ["unmapped"])
    attrs = nested_map(unmapped, ["log_attributes"])
    attr_falco = Map.get(attrs, "falco") || Map.get(attrs, :falco)

    Map.get(unmapped, "falco") ||
      Map.get(unmapped, :falco) ||
      attr_falco ||
      %{}
  end

  def waf_payload(event) when is_map(event) do
    unmapped = nested_map(event, ["unmapped"])
    attrs = nested_map(unmapped, ["log_attributes"])

    payload =
      Map.get(unmapped, "waf") ||
        Map.get(unmapped, :waf) ||
        Map.get(attrs, "waf") ||
        Map.get(attrs, :waf)

    meaningful_payload(payload)
  end

  def waf_payload(_), do: %{}

  defp security_signal(event) when is_map(event) do
    metadata = Map.get(event, "metadata") || Map.get(event, :metadata) || %{}
    signal = Map.get(metadata, "security_signal") || Map.get(metadata, :security_signal) || %{}

    if is_map(signal), do: signal, else: %{}
  end

  def nested_map(map, path) when is_map(map) and is_list(path) do
    case nested_value(map, path) do
      %{} = nested -> nested
      _ -> %{}
    end
  end

  def nested_map(_, _), do: %{}

  def nested_value(map, [key]) when is_map(map), do: map_value(map, key)

  def nested_value(map, [key | rest]) when is_map(map) do
    case map_value(map, key) do
      %{} = nested -> nested_value(nested, rest)
      _ -> nil
    end
  end

  def nested_value(_, _), do: nil

  def map_value(map, key) when is_map(map) and is_binary(key) do
    Map.get(map, key) ||
      Enum.find_value(map, fn
        {map_key, value} when is_atom(map_key) ->
          if Atom.to_string(map_key) == key, do: value

        _ ->
          nil
      end)
  end

  def map_value(_, _), do: nil

  defp log_attribute(event, key) when is_map(event) do
    attrs = nested_map(event, ["unmapped", "log_attributes"])
    Map.get(attrs, key) || Map.get(attrs, log_attribute_atom_key(key))
  end

  defp log_attribute_atom_key("event_type"), do: :event_type
  defp log_attribute_atom_key(_key), do: :__unknown__

  defp meaningful_payload(payload) when is_map(payload) do
    payload
    |> Enum.reject(fn {_key, value} -> Presentation.blank?(value) end)
    |> Map.new()
  end

  defp meaningful_payload(_payload), do: %{}

  defp meaningful_map?(map) when is_map(map), do: Enum.any?(map, fn {_key, value} -> not Presentation.blank?(value) end)

  defp meaningful_map?(_map), do: false

  def waf_src_ip(event) do
    waf = waf_payload(event)

    waf_value(waf, "client_ip") ||
      get_in(event, ["src_endpoint", "ip"]) ||
      get_in(event, [:src_endpoint, :ip])
  end

  def waf_value(map, key) when is_map(map) do
    Map.get(map, key) || Map.get(map, waf_atom_key(key))
  end

  def waf_value(_, _), do: nil

  defp waf_atom_key("client_ip"), do: :client_ip
  defp waf_atom_key("request_id"), do: :request_id
  defp waf_atom_key("request_path"), do: :request_path
  defp waf_atom_key("rule_id"), do: :rule_id
  defp waf_atom_key("rule_message"), do: :rule_message
  defp waf_atom_key("rule_severity"), do: :rule_severity
  defp waf_atom_key("source"), do: :source
  defp waf_atom_key("waf_policy"), do: :waf_policy
  defp waf_atom_key(_), do: :__unknown__
end
