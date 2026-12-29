defmodule ServiceRadarWebNGWeb.InterfaceLive.Show.Settings do
  @moduledoc false

  alias ServiceRadar.Inventory.InterfaceMetrics

  def egress_form_values(settings) do
    %{
      "internet_egress" => settings_value(settings, :internet_egress) == true,
      "egress_upstream_asn" => to_form_str(settings_raw_value(settings, :egress_upstream_asn)),
      "egress_vantage_id" => to_form_str(settings_raw_value(settings, :egress_vantage_id)),
      "egress_port_speed_mbps" => to_form_str(settings_raw_value(settings, :egress_port_speed_mbps))
    }
  end

  def settings_raw_value(nil, _key), do: nil
  def settings_raw_value(settings, key) when is_map(settings), do: Map.get(settings, key)
  def settings_raw_value(_, _), do: nil

  defp to_form_str(nil), do: ""
  defp to_form_str(val), do: to_string(val)

  def trim_if_binary(val) when is_binary(val), do: String.trim(val)
  def trim_if_binary(val), do: val

  def parse_optional_pos_int(nil, _label), do: {:ok, nil}

  def parse_optional_pos_int(val, label) when is_binary(val) do
    trimmed = String.trim(val)

    if trimmed == "" do
      {:ok, nil}
    else
      case Integer.parse(trimmed) do
        {n, ""} when n > 0 -> {:ok, n}
        _ -> {:error, "#{label} must be a positive integer"}
      end
    end
  end

  def parse_optional_pos_int(val, _label) when is_integer(val) and val > 0, do: {:ok, val}
  def parse_optional_pos_int(_val, label), do: {:error, "#{label} must be a positive integer"}

  def settings_value(nil, _key), do: false
  def settings_value(settings, key) when is_struct(settings), do: Map.get(settings, key, false)
  def settings_value(settings, key) when is_map(settings), do: Map.get(settings, key, false)
  def settings_value(_, _), do: false

  def settings_list_value(nil, _key), do: []

  def settings_list_value(settings, key) when is_struct(settings), do: normalize_list(Map.get(settings, key))

  def settings_list_value(settings, key) when is_map(settings), do: normalize_list(Map.get(settings, key))

  def settings_list_value(_, _), do: []

  defp normalize_list(value) when is_list(value), do: value
  defp normalize_list(_), do: []

  def settings_map_value(nil, _key), do: %{}

  def settings_map_value(settings, key) when is_struct(settings), do: normalize_map(Map.get(settings, key))

  def settings_map_value(settings, key) when is_map(settings), do: normalize_map(Map.get(settings, key))

  def settings_map_value(_, _), do: %{}

  def normalize_map(value) when is_map(value), do: value
  def normalize_map(_), do: %{}

  # Metric settings helpers

  def percentage_available?(metric_name, interface),
    do: InterfaceMetrics.octet_counter?(metric_name) and has_interface_speed?(interface)

  def has_interface_speed?(interface), do: is_number(InterfaceMetrics.link_speed_bps(interface))

  def config_value(config, key, default \\ nil)

  def config_value(config, key, default) when is_map(config) do
    Enum.find([Map.get(config, key), Map.get(config, Atom.to_string(key))], default, &(not is_nil(&1)))
  end

  def config_value(_, _key, default), do: default

  def parse_int(nil), do: nil
  def parse_int(""), do: nil

  def parse_int(value) when is_binary(value) do
    case Integer.parse(value) do
      {int, ""} -> int
      _ -> nil
    end
  end

  def parse_int(value) when is_integer(value), do: value
  def parse_int(_), do: nil
end
