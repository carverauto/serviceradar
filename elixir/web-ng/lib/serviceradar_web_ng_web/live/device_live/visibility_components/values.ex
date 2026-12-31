defmodule ServiceRadarWebNGWeb.DeviceLive.VisibilityComponents.Values do
  @moduledoc false

  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.DeviceLive.DeviceStateData

  def decode_metadata_payload(nil), do: %{}
  def decode_metadata_payload(value) when is_map(value) or is_list(value), do: value

  def decode_metadata_payload(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, decoded} -> decoded
      _ -> %{}
    end
  end

  def decode_metadata_payload(_value), do: %{}

  def metadata_lookup(metadata, key) when is_map(metadata) do
    Map.get(metadata, key)
  end

  def metadata_lookup(_metadata, _key), do: nil

  def metadata_timestamp(nil), do: nil

  def metadata_timestamp(value) do
    case parse_datetime(value) do
      {:ok, %DateTime{} = datetime} -> datetime
      _ -> value
    end
  end

  def metadata_uptime(nil), do: nil

  def metadata_uptime(value) when is_binary(value) do
    value
    |> String.trim()
    |> Integer.parse()
    |> case do
      {integer, ""} -> metadata_uptime(integer)
      _ -> value
    end
  end

  def metadata_uptime(value) when is_number(value) and value >= 0 do
    value
    |> Kernel./(100)
    |> Float.round()
    |> trunc()
    |> metadata_duration()
  end

  def metadata_uptime(value), do: value

  defp metadata_duration(seconds) when is_integer(seconds) do
    days = div(seconds, 86_400)
    hours = seconds |> rem(86_400) |> div(3_600)
    minutes = seconds |> rem(3_600) |> div(60)

    [
      if(days > 0, do: "#{days}d"),
      if(hours > 0, do: "#{hours}h"),
      if(minutes > 0, do: "#{minutes}m")
    ]
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> "#{seconds}s"
      parts -> Enum.join(parts, " ")
    end
  end

  def metadata_present?(nil), do: false

  def metadata_present?(value) when is_binary(value) do
    String.trim(value) not in ["", "nil", "null"]
  end

  def metadata_present?(value) when is_list(value), do: value != []
  def metadata_present?(value) when is_map(value), do: map_size(value) > 0
  def metadata_present?(_value), do: true

  def format_metadata_value(nil), do: "—"
  def format_metadata_value(""), do: "—"
  def format_metadata_value(true), do: "Yes"
  def format_metadata_value(false), do: "No"

  def format_metadata_value(value) when is_binary(value) do
    value
    |> String.trim()
    |> String.slice(0, 160)
  end

  def format_metadata_value(value) when is_number(value), do: to_string(value)

  def format_metadata_value(value) when is_list(value) do
    values =
      value
      |> Enum.map(&format_metadata_value/1)
      |> Enum.reject(&(&1 in ["", "—"]))

    shown = Enum.take(values, 4)
    suffix = if length(values) > 4, do: " +#{length(values) - 4}", else: ""

    Enum.join(shown, ", ") <> suffix
  end

  def format_metadata_value(value) when is_map(value), do: "#{map_size(value)} fields"
  def format_metadata_value(value), do: value |> to_string() |> String.slice(0, 160)

  def row_metadata(row) when is_map(row) do
    case Map.get(row, "metadata") || Map.get(row, :metadata) do
      map when is_map(map) -> map
      _ -> %{}
    end
  end

  def row_metadata(_row), do: %{}

  def can_view_active_fingerprint?(scope), do: RBAC.can?(scope, "networks.sweeps.banner_grab")

  # Agent status comes from the ocsf_agents linkage resolved at load time
  # (DeviceStateData.tag_agent_device/2); the OCSF agent_list column is dead.
  def agent_device?(row), do: DeviceStateData.agent?(row)

  def default_display(nil), do: "—"
  def default_display(""), do: "—"
  def default_display(value), do: value

  def truthy?(value), do: value in [true, "true", "on", "1", 1]

  def metadata_first_value(metadata, keys) when is_map(metadata) and is_list(keys) do
    Enum.find_value(keys, fn key ->
      case Map.get(metadata, key) do
        value when value in [nil, ""] -> nil
        value -> value
      end
    end)
  end

  def summarize_json_metadata(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, decoded} -> summarize_metadata_value(decoded)
      _ -> value
    end
  end

  def summarize_json_metadata(value), do: summarize_metadata_value(value)

  defp summarize_metadata_value(value) when is_list(value) do
    case value do
      [] -> nil
      [%{} | _] -> "#{length(value)} items"
      _ -> Enum.map_join(value, ", ", &to_string/1)
    end
  end

  defp summarize_metadata_value(value) when is_map(value) do
    cond do
      map_size(value) == 0 -> nil
      is_binary(value["name"]) -> value["name"]
      is_binary(value["display"]) -> value["display"]
      true -> "#{map_size(value)} fields"
    end
  end

  defp summarize_metadata_value(value), do: value

  defp parse_datetime(%DateTime{} = dt), do: {:ok, dt}

  defp parse_datetime(%NaiveDateTime{} = ndt) do
    DateTime.from_naive(ndt, "Etc/UTC")
  end

  defp parse_datetime(value) when is_binary(value) do
    with {:error, _} <- DateTime.from_iso8601(value),
         {:ok, naive} <- NaiveDateTime.from_iso8601(value) do
      {:ok, DateTime.from_naive!(naive, "Etc/UTC")}
    else
      {:ok, datetime, _offset} -> {:ok, datetime}
      {:error, _} -> {:error, :invalid_datetime}
    end
  end

  defp parse_datetime(_), do: {:error, :invalid_datetime}

  def visibility_device_key(row) do
    time_key(Map.get(row, "uid") || Map.get(row, "device_uid") || Map.get(row, "id") || "device")
  end

  def time_key(value) do
    value
    |> to_string()
    |> String.replace(~r/[^a-zA-Z0-9_-]+/, "-")
    |> String.trim("-")
  end
end
