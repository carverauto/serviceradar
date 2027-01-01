defmodule ServiceRadar.Inventory.HardwareTelemetryProjector.Common do
  @moduledoc false

  alias ServiceRadar.Telemetry.OpticalMetrics

  @spec synthetic_telemetry_row?(map()) :: boolean()
  def synthetic_telemetry_row?(row) when is_map(row) do
    meta = row[:metadata] || %{}
    oid = meta |> Map.get("oid") |> to_string() |> String.trim()
    data_type = meta |> Map.get("data_type") |> to_string() |> String.trim()

    data_type in ["gnmi_transceiver", "gnmi_platform"] or
      String.starts_with?(oid, OpticalMetrics.optical_subject_prefix() <> ":") or
      String.starts_with?(oid, OpticalMetrics.sensor_subject_prefix() <> ":") or
      String.starts_with?(oid, OpticalMetrics.resource_subject_prefix() <> ":") or
      String.starts_with?(oid, "gnmi.transceiver.") or
      String.starts_with?(oid, "gnmi.platform.")
  end

  def synthetic_telemetry_row?(_), do: false

  def envelope_meta(meta) do
    case Map.get(meta, "meta") do
      %{} = inner -> Map.merge(meta, inner)
      _ -> meta
    end
  end

  def normalize_oid(nil), do: ""

  def normalize_oid(oid) when is_binary(oid) do
    oid |> String.trim() |> String.trim_leading(".")
  end

  def normalize_oid(other), do: other |> to_string() |> normalize_oid()

  def oid_suffix(oid, prefix) do
    dotted = prefix <> "."

    if String.starts_with?(oid, dotted) do
      String.trim_leading(oid, dotted)
    end
  end

  def raw_string(meta, fallback) do
    case blank_to_nil(meta["raw_value"]) do
      nil -> if is_nil(fallback), do: "", else: to_string(fallback)
      v -> v
    end
  end

  def scale_entity_sensor(raw, scale_code, precision) do
    scale_pow =
      case scale_code do
        1 -> -24
        2 -> -21
        3 -> -18
        4 -> -15
        5 -> -12
        6 -> -9
        7 -> -6
        8 -> -3
        9 -> 0
        10 -> 3
        11 -> 6
        12 -> 9
        13 -> 12
        14 -> 18
        15 -> 15
        _ -> 0
      end

    raw * :math.pow(10.0, scale_pow - precision)
  end

  def entity_class_from_code(3), do: "chassis"
  def entity_class_from_code(4), do: "backplane"
  def entity_class_from_code(6), do: "power_supply"
  def entity_class_from_code(7), do: "fan"
  def entity_class_from_code(8), do: "sensor"
  def entity_class_from_code(9), do: "module"
  def entity_class_from_code(10), do: "port"
  def entity_class_from_code(11), do: "stack"
  def entity_class_from_code(12), do: "cpu"
  def entity_class_from_code(_), do: "other"

  def sensor_class_from_code(c) when c in [3, 4], do: {"voltage", "V"}
  def sensor_class_from_code(5), do: {"current", "A"}
  def sensor_class_from_code(6), do: {"power", "W"}
  def sensor_class_from_code(8), do: {"temperature", "Cel"}
  def sensor_class_from_code(9), do: {"humidity", "%"}
  def sensor_class_from_code(10), do: {"fan", "rpm"}
  def sensor_class_from_code(14), do: {"power", "dBm"}
  def sensor_class_from_code(_), do: {"other", ""}

  def sensor_status_from_code(1), do: "ok"
  def sensor_status_from_code(3), do: "alert"
  def sensor_status_from_code(_), do: "unknown"

  def normalize_sensor_status(s) when s in ["ok", "warning", "alert", "unknown"], do: s
  def normalize_sensor_status(_), do: "unknown"

  def gnmi_platform_sensor_spec("gnmi.platform.fan.speed"), do: {"fan", "rpm", "fan"}

  def gnmi_platform_sensor_spec("gnmi.platform.power_supply.input_voltage"),
    do: {"voltage", "V", "input_voltage"}

  def gnmi_platform_sensor_spec("gnmi.platform.power_supply.output_power"),
    do: {"power", "W", "output_power"}

  def gnmi_platform_sensor_spec("gnmi.platform.component.temperature"),
    do: {"temperature", "Cel", "temperature"}

  def gnmi_platform_sensor_spec(_), do: nil

  def synthetic_if_name?("ifindex:" <> _), do: true
  def synthetic_if_name?(_), do: false

  def parse_float(val) when is_float(val), do: val
  def parse_float(val) when is_integer(val), do: val * 1.0

  def parse_float(val) when is_binary(val) do
    case Float.parse(String.trim(val)) do
      {num, ""} -> num
      _ -> nil
    end
  end

  def parse_float(_), do: nil

  def parse_int(val) when is_integer(val), do: val

  def parse_int(val) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {num, ""} -> num
      _ -> nil
    end
  end

  def parse_int(_), do: nil

  def blank_to_nil(nil), do: nil

  def blank_to_nil(val) when is_binary(val) do
    case String.trim(val) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  def blank_to_nil(val), do: val

  def maybe_put_if_nil(map, key, val) do
    if is_nil(Map.get(map, key)) and not is_nil(val), do: Map.put(map, key, val), else: map
  end

  def maybe_put_opt(map, _key, nil), do: map
  def maybe_put_opt(map, key, val), do: Map.put(map, key, val)

  def later_dt(%DateTime{} = a, %DateTime{} = b) do
    if DateTime.before?(a, b), do: b, else: a
  end

  def later_dt(nil, b), do: b
  def later_dt(a, _), do: a
end
