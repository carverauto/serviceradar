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
    attrs = Enum.map(~w(resource_attributes attributes), &document(row[&1]))
    direct(Enum.flat_map(attrs, &values(&1, @device_keys)), attrs)
  end

  def extract("events", row) do
    meta = document(row["metadata"])
    unmapped = document(row["unmapped"])
    service = document(meta["service_radar"])
    device = document(row["device"])
    diagnostics = document(document(meta["serviceradar"])["diagnostics"])
    group = document(diagnostics["group_values"])
    legacy = document(unmapped["group_values"])

    refs =
      [group["device"], legacy["device"], device["uid"], row["device_uid"], row["device_id"], unmapped["device_uid"]] ++
        values(meta, @device_keys)

    direct(refs, [row, meta, unmapped, service, diagnostics, group, legacy, device])
  end

  def extract("alerts", row) do
    case {row["device_uid"], row["event_id"]} do
      {nil, nil} ->
        {:unresolved, "missing_reference"}

      {nil, value} ->
        case uuid(value) do
          nil -> {:unresolved, "invalid_reference"}
          id -> {:event, id}
        end

      {uid, _} ->
        direct([uid], [])
    end
  end

  defp values(doc, keys), do: Enum.flat_map(keys, &[doc[&1], path(doc, String.split(&1, "."))])

  defp path(value, []), do: value
  defp path(map, [key | rest]) when is_map(map), do: path(map[key], rest)
  defp path(_, _), do: nil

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

  defp document(value) when is_map(value), do: value

  defp document(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, map} when is_map(map) -> map
      _ -> %{}
    end
  end

  defp document(_), do: %{}
end
