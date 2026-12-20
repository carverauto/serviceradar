defmodule ServiceRadarWebNG.SRQL.ResourceContext.Reference do
  @moduledoc """
  Typed source references. An inventory UID must be an explicit subject, never
  an address, display name, arbitrary UUID or a collector for a narrower target.
  """

  @device ~r/\Asr:[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\z/
  @device_keys ~w(serviceradar.device.uid serviceradar.device_uid service_radar.device_uid service_radar.device.uid serviceradar.device_id service_radar.device_id device_id device_uid)
  @narrow_keys ~w(guest_id guest_type vmid guest_provider_ref virtual_machine_id)

  def uuid(value) when is_binary(value) and byte_size(value) == 36 do
    case Ecto.UUID.cast(value) do
      {:ok, id} -> id
      :error -> nil
    end
  end

  def uuid(value) when is_binary(value) and byte_size(value) == 16 do
    case Ecto.UUID.load(value) do
      {:ok, id} -> id
      :error -> nil
    end
  end

  def uuid(_), do: nil

  def extract("logs", row) do
    row
    |> typed([{"resource_attributes", @device_keys}, {"attributes", @device_keys}])
    |> scan()
  end

  def extract("events", row) do
    metadata = document(row["metadata"])
    service = object(metadata["service_radar"])

    row
    |> typed([
      {"metadata", ["serviceradar.diagnostics.group_values.device" | @device_keys]},
      {"unmapped", ["group_values.device" | @device_keys]},
      {"device", ["uid" | @device_keys]},
      {"observables", @device_keys}
    ])
    |> then(&[{row, ~w(device_uid device_id)} | &1])
    |> scan(service, [row, metadata, document(row["unmapped"])])
  end

  def extract("alerts", row) do
    meta = document(row["metadata"])
    diagnostics = object(meta["incident_diagnostics"])
    groups = [meta, object(meta["incident_group_values"]), diagnostics, object(diagnostics["group_values"])]

    case {row["device_uid"], row["event_id"]} do
      {nil, value} when not is_nil(value) ->
        cond do
          Enum.any?(groups, &narrower?/1) -> {:unresolved, "unsupported_reference"}
          id = uuid(value) -> {:event, id}
          true -> {:unresolved, "invalid_reference"}
        end

      {uid, _} ->
        direct([uid], groups)
    end
  end

  defp typed(row, specs), do: Enum.map(specs, fn {field, keys} -> {document(row[field]), keys} end)

  defp scan(specs, service \\ nil, sources \\ []) do
    {refs, maps} =
      for {doc, keys} <- specs, key <- keys, reduce: {[], []} do
        {refs, maps} ->
          {value, parents} = walk(doc, String.split(key, "."), [])
          {[doc[key], value | refs], [doc | parents] ++ maps}
      end

    documents = Enum.uniq(maps)

    if is_map(service) and Enum.any?(documents, &narrower?/1) do
      guest(producer(service), sources, documents, refs)
    else
      direct(refs, documents)
    end
  end

  defp walk(value, [], parents), do: {value, parents}

  defp walk(map, [key | rest], parents) when is_map(map), do: walk(map[key], rest, [map | parents])
  defp walk(_, _, parents), do: {nil, parents}

  defp direct(values, documents) do
    refs = values |> Enum.reject(&is_nil/1) |> Enum.uniq()

    cond do
      Enum.any?(documents, &narrower?/1) -> {:unresolved, "unsupported_reference"}
      refs == [] -> {:unresolved, "missing_reference"}
      not Enum.all?(refs, &(is_binary(&1) and Regex.match?(@device, &1))) -> {:unresolved, "invalid_reference"}
      length(refs) > 1 -> {:ambiguous, "conflicting_references"}
      true -> {:device, hd(refs)}
    end
  end

  def device?(value), do: is_binary(value) and Regex.match?(@device, value)

  defp producer(%{"plugin_id" => id} = service) do
    declared = for claim <- [service["source_type"], object(service["signal_schema"])["producer_id"]], claim, do: claim
    owner = {service["agent_id"], service["partition_id"]}

    cond do
      not is_nil(service["addon_id"]) or Enum.uniq(declared) != ["proxmox-inventory"] -> nil
      id == "proxmox-inventory" -> :plugin
      is_binary(id) and uuid(id) == id and Enum.all?(Tuple.to_list(owner), &present?/1) -> {:assignment, id, owner}
      true -> nil
    end
  end

  defp producer(_), do: nil
  defp present?(value), do: is_binary(value) and value != ""

  defp guest(nil, _, _, _), do: {:unresolved, "unsupported_reference"}

  defp guest(producer, sources, documents, refs) do
    keys = values(documents, "condition_key")

    with [key] when is_binary(key) <- keys,
         [^key] <- values(sources, "condition_key"),
         ["proxmox", metric, "sr", id, type, number]
         when metric in ~w(guest_memory guest_disk guest_cpu) and type in ~w(qemu lxc) <- String.split(key, ":", parts: 7),
         target = "sr:" <> id,
         {:valid, true} <- {:valid, device?(target) and Regex.match?(~r/\A[1-9][0-9]{0,8}\z/, number)},
         kind = if(type == "qemu", do: "vm", else: "container"),
         {:device, ^target} <- direct([target | refs], []),
         true <- values(documents, "vmid") in [[], [number], [String.to_integer(number)]],
         true <- values(documents, "guest_type") in [[], [type], [kind]],
         true <- Enum.all?(~w(guest_id guest_provider_ref virtual_machine_id), &(values(documents, &1) == [])) do
      {:guest, {target, kind, String.to_integer(number)}, producer}
    else
      _ when length(keys) > 1 -> {:ambiguous, "conflicting_references"}
      {:ambiguous, _} = conflict -> conflict
      false -> {:ambiguous, "conflicting_references"}
      _ -> {:unresolved, "invalid_reference"}
    end
  end

  defp values(docs, key), do: for(doc <- docs, Map.has_key?(doc, key), uniq: true, do: doc[key])

  defp narrower?(doc) do
    condition = doc["condition_key"]

    Enum.any?(@narrow_keys, &Map.has_key?(doc, &1)) or
      (is_binary(condition) and String.contains?(condition, ["proxmox:guest", ":qemu:", ":lxc:"]))
  end

  defp object(value) when is_map(value), do: value
  defp object(_), do: %{}

  defp document(value) when is_map(value), do: value

  defp document(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, map} when is_map(map) -> map
      _ -> %{}
    end
  end

  defp document(_), do: %{}
end
