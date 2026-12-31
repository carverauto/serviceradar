defmodule ServiceRadarWebNGWeb.DeviceLive.VisibilityComponents.Listeners do
  @moduledoc false

  alias ServiceRadarWebNGWeb.DeviceLive.VisibilityComponents.Values

  def process_listener_snapshot(row) when is_map(row) do
    metadata = Values.row_metadata(row)

    payload =
      metadata
      |> Values.metadata_lookup("local_processes")
      |> Values.decode_metadata_payload()

    entries =
      payload
      |> process_listener_payload_entries(metadata)
      |> Enum.map(&process_listener_entry/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.sort_by(fn row ->
        {row.transport_protocol || "", row.local_ip || "", row.local_port || 0, row.pid || 0}
      end)

    %{
      fingerprint:
        Values.metadata_lookup(payload, "fingerprint") ||
          Values.metadata_lookup(metadata, "local_processes.fingerprint"),
      observed_at: process_listener_observed_at(payload, metadata),
      entries: entries
    }
  end

  def process_listener_snapshot(_row), do: %{fingerprint: nil, observed_at: nil, entries: []}

  def process_listener_rows(row), do: row |> process_listener_snapshot() |> Map.get(:entries, [])

  def process_listener_summary_entry_count(row) when is_map(row) do
    case row
         |> Values.row_metadata()
         |> Values.metadata_lookup("local_processes.entry_count")
         |> process_listener_integer() do
      count when is_integer(count) and count > 0 -> count
      _ -> 0
    end
  end

  def process_listener_summary_entry_count(_row), do: 0

  defp process_listener_payload_entries(payload, metadata) when is_map(payload) do
    entries =
      Values.metadata_lookup(payload, "entries") ||
        Values.metadata_lookup(metadata, "local_processes.entries")

    decode_process_listener_entries(entries)
  end

  defp process_listener_payload_entries(payload, _metadata) when is_list(payload), do: payload

  defp process_listener_payload_entries(_payload, metadata) do
    metadata
    |> Values.metadata_lookup("local_processes.entries")
    |> decode_process_listener_entries()
  end

  defp decode_process_listener_entries(entries) do
    case Values.decode_metadata_payload(entries) do
      list when is_list(list) -> list
      _ -> []
    end
  end

  defp process_listener_entry(entry) when is_map(entry) do
    %{
      local_ip: process_listener_value(entry, ["local_ip", "localIp"]),
      local_port: process_listener_integer(process_listener_value(entry, ["local_port", "localPort"])),
      transport_protocol:
        entry
        |> process_listener_value(["transport_protocol", "transportProtocol"])
        |> process_listener_protocol(),
      pid: process_listener_integer(process_listener_value(entry, ["pid"])),
      tgid: process_listener_integer(process_listener_value(entry, ["tgid"])),
      uid: process_listener_integer(process_listener_value(entry, ["uid"])),
      gid: process_listener_integer(process_listener_value(entry, ["gid"])),
      comm: process_listener_value(entry, ["comm"]),
      redacted_cmdline:
        entry
        |> process_listener_value(["redacted_cmdline", "redactedCmdline"])
        |> process_listener_cmdline_parts(),
      container_id: process_listener_value(entry, ["container_id", "containerId"])
    }
  end

  defp process_listener_entry(_entry), do: nil

  defp process_listener_value(map, keys) when is_map(map) and is_list(keys) do
    Enum.find_value(keys, fn key ->
      Map.get(map, key) || process_listener_atom_value(map, key)
    end)
  end

  defp process_listener_atom_value(map, key) when is_binary(key) do
    Map.get(map, String.to_existing_atom(key))
  rescue
    ArgumentError -> nil
  end

  defp process_listener_integer(value) when is_integer(value), do: value

  defp process_listener_integer(value) when is_binary(value) do
    value
    |> String.trim()
    |> Integer.parse()
    |> case do
      {integer, ""} -> integer
      _ -> nil
    end
  end

  defp process_listener_integer(_value), do: nil

  defp process_listener_protocol(value) when is_binary(value) do
    value
    |> String.trim()
    |> String.upcase()
  end

  defp process_listener_protocol(_value), do: nil

  defp process_listener_observed_at(payload, metadata) do
    value =
      Values.metadata_lookup(payload, "observed_at") ||
        Values.metadata_lookup(metadata, "local_processes.observed_at") ||
        process_listener_unix_nano_timestamp(
          Values.metadata_lookup(payload, "observed_at_unix_nano") ||
            Values.metadata_lookup(payload, "observedAtUnixNano") ||
            Values.metadata_lookup(metadata, "local_processes.observed_at_unix_nano")
        )

    Values.metadata_timestamp(value)
  end

  defp process_listener_unix_nano_timestamp(nil), do: nil

  defp process_listener_unix_nano_timestamp(value) when is_binary(value) do
    value
    |> String.trim()
    |> Integer.parse()
    |> case do
      {integer, ""} -> process_listener_unix_nano_timestamp(integer)
      _ -> nil
    end
  end

  defp process_listener_unix_nano_timestamp(value) when is_integer(value) do
    case DateTime.from_unix(value, :nanosecond) do
      {:ok, dt} -> dt
      _ -> nil
    end
  end

  defp process_listener_unix_nano_timestamp(_value), do: nil

  defp process_listener_cmdline_parts(value) when is_list(value) do
    value
    |> Enum.map(&to_string/1)
    |> Enum.reject(&(String.trim(&1) == ""))
  end

  defp process_listener_cmdline_parts(value) when is_binary(value) do
    case String.trim(value) do
      "" ->
        []

      trimmed ->
        case Jason.decode(trimmed) do
          {:ok, decoded} -> process_listener_cmdline_parts(decoded)
          _ -> [trimmed]
        end
    end
  end

  defp process_listener_cmdline_parts(_value), do: []

  def process_listener_endpoint(row) do
    ip = Values.default_display(row.local_ip)
    port = Values.default_display(row.local_port)

    if is_binary(ip) and String.contains?(ip, ":") do
      "[#{ip}]:#{port}"
    else
      "#{ip}:#{port}"
    end
  end

  def process_listener_uid_gid(row) do
    uid = Values.default_display(row.uid)
    gid = Values.default_display(row.gid)
    "#{uid}/#{gid}"
  end

  def process_listener_container(nil), do: "—"
  def process_listener_container(""), do: "—"
  def process_listener_container(value) when is_binary(value), do: String.slice(value, 0, 12)
  def process_listener_container(value), do: to_string(value)

  def process_listener_cmdline([]), do: "—"
  def process_listener_cmdline(parts) when is_list(parts), do: Enum.join(parts, " ")
  def process_listener_cmdline(value), do: Values.default_display(value)
end
