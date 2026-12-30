defmodule ServiceRadar.Inventory.Discovery.Decoders.Process do
  @moduledoc """
  Decodes a `serviceradar.netprobe.process.v1` payload into a device observation.

  Ported from `go/pkg/agent/netprobe/translator.go`
  (`ProcessSnapshotToDiscoveredDevice`), whose output is pinned as golden
  fixtures so this port can be SHOWN to be behavior-preserving.

  This payload is different in kind from the fingerprint and DPI ones beside it.
  Those describe some OTHER host the collector observed; this describes the
  listening sockets of the agent's own host.

  Emits OBSERVATIONS ONLY; identity is stamped by `DiscoveryIngestor`.

  ## The address does not name the device

  `ProcessSnapshotBatch.subject_ip` is the address the agent collected from. The
  observation carries it, as the Go translator's did, but the schema is registered
  with `subject: :agent_host`: `DiscoveryIngestor` removes the address and the
  attested `agent_id` picks the device. A host with several addresses can report
  one that its device record does not hold, so a listing matched by address was
  dropped there, or would have been written to whichever device did hold it.

  A snapshot with no address is therefore still decoded.

  The schema is also `:enrichment_only`: a listing never creates a device, so an
  agent that is linked to none has its listing dropped.
  """

  alias Serviceradar.Agent.Netprobe.V1.ProcessSnapshot
  alias Serviceradar.Agent.Netprobe.V1.ProcessSnapshotBatch
  alias ServiceRadar.Inventory.Discovery.Decoders.Timestamps

  @base "local_processes"
  @max_entries 256

  @type observation :: %{optional(String.t()) => term()}
  @type stats :: %{atom() => non_neg_integer()}

  @spec decode(binary()) :: {:ok, [observation()], stats()} | {:error, term()}
  def decode(payload) when is_binary(payload) do
    case safe_decode(payload) do
      {:ok, %ProcessSnapshotBatch{snapshot: nil}} ->
        {:ok, [], %{snapshots: 0, observations: 0}}

      {:ok, %ProcessSnapshotBatch{snapshot: snapshot, subject_ip: subject_ip}} ->
        translate(snapshot, trim(subject_ip))

      {:error, reason} ->
        {:error, reason}
    end
  end

  def decode(_payload), do: {:error, :invalid_payload}

  defp safe_decode(payload) do
    {:ok, ProcessSnapshotBatch.decode(payload)}
  rescue
    error -> {:error, {:decode_failed, Exception.message(error)}}
  end

  defp translate(%ProcessSnapshot{} = snapshot, ip) do
    observation = put_address(%{"metadata" => metadata(snapshot)}, ip, observed_text(snapshot))
    {:ok, [observation], %{snapshots: 1, observations: 1}}
  end

  defp put_address(observation, "", _observed_text), do: observation

  defp put_address(observation, ip, observed_text) do
    observation
    |> Map.put("ip", ip)
    |> Map.update!("metadata", fn metadata ->
      metadata
      |> Map.put("_alias_last_seen_ip", ip)
      |> put_observed_at(ip, observed_text)
    end)
  end

  defp observed_text(snapshot), do: Timestamps.rfc3339_nano(snapshot.observed_at_unix_nano || 0)

  defp metadata(%ProcessSnapshot{} = snapshot) do
    entries = snapshot.entries || []

    Map.merge(
      %{
        "#{@base}.schema" => "summary_v1",
        "#{@base}.fingerprint" => trim(snapshot.fingerprint),
        "#{@base}.observed_at" => observed_text(snapshot),
        "#{@base}.observed_at_unix_nano" =>
          Integer.to_string(snapshot.observed_at_unix_nano || 0),
        "#{@base}.entries" => encode_entries(entries)
      },
      summary(entries)
    )
  end

  defp encode_entries(entries) do
    entries
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&entry_map/1)
    |> Enum.sort_by(&entry_sort_key/1)
    |> Enum.take(@max_entries)
    |> Jason.encode!()
  end

  defp entry_map(entry) do
    cmdline =
      (entry.redacted_cmdline || [])
      |> Enum.map(&trim/1)
      |> Enum.reject(&(&1 == ""))

    container_id = trim(entry.container_id)

    %{
      "local_ip" => trim(entry.local_ip),
      "local_port" => entry.local_port || 0,
      "transport_protocol" => entry.transport_protocol |> trim() |> String.downcase(),
      "pid" => entry.pid || 0,
      "tgid" => entry.tgid || 0,
      "uid" => entry.uid || 0,
      "gid" => entry.gid || 0,
      "comm" => trim(entry.comm)
    }
    |> maybe_put_non_empty("redacted_cmdline", cmdline)
    |> maybe_put_non_empty("container_id", container_id)
  end

  defp entry_sort_key(entry) do
    {
      entry["transport_protocol"],
      entry["local_ip"],
      entry["local_port"],
      entry["pid"],
      entry["tgid"],
      entry["comm"]
    }
  end

  defp maybe_put_non_empty(map, _key, []), do: map
  defp maybe_put_non_empty(map, _key, ""), do: map
  defp maybe_put_non_empty(map, key, value), do: Map.put(map, key, value)

  defp put_observed_at(metadata, ip, ""), do: Map.put(metadata, "ip_alias:" <> ip, "")

  defp put_observed_at(metadata, ip, text) do
    metadata
    |> Map.put("_alias_last_seen_at", text)
    |> Map.put("ip_alias:" <> ip, text)
  end

  defp summary(entries) do
    entries
    |> Enum.reject(&is_nil/1)
    |> Enum.reduce(
      %{
        count: 0,
        processes: MapSet.new(),
        ports: MapSet.new(),
        protocols: MapSet.new(),
        containers: MapSet.new(),
        per_protocol: %{}
      },
      &accumulate/2
    )
    |> emit()
  end

  defp accumulate(entry, acc) do
    protocol = entry.transport_protocol |> trim() |> String.downcase()
    port = entry.local_port || 0

    acc
    |> Map.update!(:count, &(&1 + 1))
    |> update_set(:processes, identity_key(entry))
    |> update_set(:containers, trim(entry.container_id))
    |> update_set(:protocols, protocol)
    |> count_port(protocol, port)
  end

  defp count_port(acc, _protocol, port) when port <= 0, do: acc

  defp count_port(acc, "", port) do
    Map.update!(acc, :ports, &MapSet.put(&1, Integer.to_string(port)))
  end

  defp count_port(acc, protocol, port) do
    text = Integer.to_string(port)

    acc
    |> Map.update!(:ports, &MapSet.put(&1, protocol <> ":" <> text))
    |> Map.update!(:per_protocol, fn per ->
      Map.update(per, protocol, MapSet.new([text]), &MapSet.put(&1, text))
    end)
  end

  defp emit(acc) do
    base = %{
      "#{@base}.entry_count" => Integer.to_string(acc.count),
      "#{@base}.process_count" => Integer.to_string(MapSet.size(acc.processes)),
      "#{@base}.port_count" => Integer.to_string(MapSet.size(acc.ports)),
      "#{@base}.container_count" => Integer.to_string(MapSet.size(acc.containers)),
      "#{@base}.protocols" => acc.protocols |> Enum.sort() |> Enum.join(",")
    }

    # Only protocols PRESENT in this snapshot get a per-protocol count. That is
    # the Go behaviour, and it is also why `local_processes.*` went monotonic
    # before device metadata merged in the database: a protocol that disappeared
    # left its old count behind forever.
    Enum.reduce(acc.per_protocol, base, fn {protocol, ports}, out ->
      Map.put(out, "#{@base}.#{protocol}_port_count", Integer.to_string(MapSet.size(ports)))
    end)
  end

  defp identity_key(entry) do
    cond do
      (entry.tgid || 0) > 0 -> "tgid:" <> Integer.to_string(entry.tgid)
      (entry.pid || 0) > 0 -> "pid:" <> Integer.to_string(entry.pid)
      trim(entry.comm) != "" -> "comm:" <> trim(entry.comm)
      true -> ""
    end
  end

  defp update_set(acc, _key, ""), do: acc
  defp update_set(acc, key, value), do: Map.update!(acc, key, &MapSet.put(&1, value))

  defp trim(nil), do: ""
  defp trim(value), do: value |> to_string() |> String.trim()
end
