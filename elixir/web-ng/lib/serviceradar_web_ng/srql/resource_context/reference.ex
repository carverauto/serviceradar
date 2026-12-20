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
    row
    |> typed([
      {"metadata", ["serviceradar.diagnostics.group_values.device" | @device_keys]},
      {"unmapped", ["group_values.device" | @device_keys]},
      {"device", ["uid" | @device_keys]},
      {"observables", @device_keys}
    ])
    |> then(&[{row, ~w(device_uid device_id)} | &1])
    |> scan()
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

  defp scan(specs) do
    {refs, maps} =
      for {doc, keys} <- specs, key <- keys, reduce: {[], []} do
        {refs, maps} ->
          {value, parents} = walk(doc, String.split(key, "."), [])
          {[doc[key], value | refs], [doc | parents] ++ maps}
      end

    direct(Enum.reverse(refs), maps)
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

  # Reserve provider-specific bindings for authoritative inventory resolution.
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
