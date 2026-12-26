defmodule ServiceRadar.Inventory.Sync.Lookups do
  @moduledoc """
  Bulk identity lookups for sync batches (identifier map, IP map, alias map)
  and per-update cached resolution.
  """

  import Ecto.Query

  alias ServiceRadar.Identity.AliasPolicy
  alias ServiceRadar.Identity.DeviceAliasState
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceIdentifier
  alias ServiceRadar.Inventory.Identity.Ids
  alias ServiceRadar.Inventory.Identity.Mac
  alias ServiceRadar.Inventory.IdentityReconciler
  alias ServiceRadar.Inventory.Sync.SourcePolicy
  alias ServiceRadar.Repo

  require Logger

  # Extract all identifiers from all updates for bulk lookup
  def extract_all_identifiers(updates) do
    updates
    |> Enum.flat_map(&update_identifiers/1)
    |> Enum.uniq()
  end

  @doc """
  The `{type, value, partition}` keys one update may be looked up by.

  Shared with `matches_existing_device?/2` on purpose. A gate that decided
  "this update matched nothing" from a different identifier set than the one
  the lookup actually queried would reject updates whose identifier was never
  searched for -- and would do it silently, since a miss and a never-queried
  identifier look identical in the result map.
  """
  def update_identifiers(update) do
    ids = SourcePolicy.effective_identifiers(update)
    partition = ids.partition

    mac_values =
      if SourcePolicy.include_mac_identifier?(update) do
        ids
        |> IdentityReconciler.mac_lookup_values()
        |> Mac.lookup_macs_with_siblings()
      else
        []
      end

    update
    |> SourcePolicy.identifier_types(ids)
    |> Enum.reduce([], fn id_type, acc ->
      id_type
      |> Ids.get_identifier_values(ids)
      |> Enum.reduce(acc, &maybe_add_id(&2, id_type, &1, partition))
    end)
    |> then(fn acc ->
      Enum.reduce(mac_values, acc, &maybe_add_id(&2, :mac, &1, partition))
    end)
  end

  @doc """
  True when at least one of this update's identifiers already names a device in
  `existing_mappings` (the map returned by `bulk_lookup_identifiers/1`).

  Used by the enrichment-only gate, which must distinguish "this update
  describes a device we know" from "this update would create one".
  """
  def matches_existing_device?(update, existing_mappings) when is_map(existing_mappings) do
    update
    |> update_identifiers()
    |> Enum.any?(&Map.has_key?(existing_mappings, &1))
  end

  defp maybe_add_id(acc, _type, nil, _partition), do: acc
  defp maybe_add_id(acc, _type, "", _partition), do: acc
  defp maybe_add_id(acc, type, value, partition), do: [{type, value, partition} | acc]

  # Bulk lookup device identifiers.
  # DB connection's search_path determines the schema
  def bulk_lookup_identifiers(identifiers) do
    case lookup_identifiers_strict(identifiers) do
      {:ok, mappings} ->
        mappings

      {:error, e} ->
        Logger.warning("Bulk identifier lookup failed: #{inspect(e)}")
        %{}
    end
  end

  @doc """
  The holders of `identifiers` (`{type, value, partition}` keys), as `bulk_lookup_identifiers/1`
  gives them, or `{:error, reason}` when the lookup fails. A caller that must not read a failure
  as "nobody holds them" uses this one.
  """
  @spec lookup_identifiers_strict([{atom(), String.t(), String.t()}]) ::
          {:ok, %{{atom(), String.t(), String.t()} => String.t()}} | {:error, term()}
  def lookup_identifiers_strict([]), do: {:ok, %{}}

  def lookup_identifiers_strict(identifiers) do
    {:ok,
     identifiers
     |> Enum.uniq_by(fn {type, value, partition} -> {to_string(type), value, partition} end)
     |> lookup_identifier_chunk()
     |> Enum.reduce(%{}, &identifier_row_to_map/2)}
  rescue
    e -> {:error, e}
  end

  defp lookup_identifier_chunk(identifiers) do
    {types, values, partitions} =
      Enum.reduce(identifiers, {[], [], []}, fn {type, value, partition}, {ts, vs, ps} ->
        {[to_string(type) | ts], [value | vs], [partition | ps]}
      end)

    query =
      from(di in DeviceIdentifier,
        join:
          k in fragment(
            "SELECT * FROM unnest(?::text[], ?::text[], ?::text[]) AS k(identifier_type, identifier_value, partition)",
            ^types,
            ^values,
            ^partitions
          ),
        on:
          di.identifier_type == k.identifier_type and
            di.identifier_value == k.identifier_value and
            di.partition == k.partition,
        select: {di.identifier_type, di.identifier_value, di.partition, di.device_id}
      )

    Repo.all(query)
  end

  defp identifier_row_to_map({type, value, partition, device_id}, acc) do
    type_atom =
      case type do
        type when is_binary(type) -> String.to_atom(type)
        type when is_atom(type) -> type
        _ -> nil
      end

    if type_atom == nil do
      acc
    else
      key = {type_atom, value, partition}
      Map.put(acc, key, device_id)
    end
  end

  # Bulk lookup devices by IP.
  # DB connection's search_path determines the schema.
  #
  # A failure becomes an empty map, matching `bulk_lookup_identifiers/1`. A caller that must
  # not mint a device for an address the store could not be asked about uses `lookup_ips_strict/1`.
  def bulk_lookup_by_ip([]), do: %{}

  def bulk_lookup_by_ip(updates) do
    case lookup_ips_strict(updates) do
      {:ok, mappings} ->
        mappings

      {:error, e} ->
        Logger.warning("Bulk IP lookup failed: #{inspect(e)}")
        %{}
    end
  end

  @doc """
  Holders of the updates' addresses, or `{:error, reason}` when the read fails.

  `bulk_lookup_by_ip/1` turns that failure into an empty map. Resolving a batch against the
  empty map mints a device for every address-only update, including addresses another device
  already holds.
  """
  @spec lookup_ips_strict([map()]) :: {:ok, %{String.t() => String.t()}} | {:error, term()}
  def lookup_ips_strict([]), do: {:ok, %{}}

  def lookup_ips_strict(updates) do
    case extract_ips(updates) do
      [] ->
        {:ok, %{}}

      ips ->
        with {:ok, alias_rows} <- alias_holder_rows(ips) do
          {:ok, select_address_holders(alias_rows ++ primary_holder_rows(ips))}
        end
    end
  rescue
    e -> {:error, e}
  end

  defp extract_ips(updates) do
    updates
    |> Enum.map(& &1.ip)
    |> Enum.filter(&(&1 not in [nil, ""]))
    |> Enum.uniq()
  end

  defp primary_holder_rows(ips) do
    Repo.all(
      from(d in Device,
        where: d.ip in ^ips,
        order_by: [asc: d.ip],
        order_by: ^Device.address_holder_order(),
        select: {d.ip, d.uid, d.deleted_at}
      )
    )
  end

  # Each address goes to a live holder first, in the order of `rows`; with none, to the most
  # recently deleted (`Device.address_holder_order/0`).
  defp select_address_holders(rows) do
    rows
    |> Enum.filter(fn {_ip, uid, _deleted_at} -> IdentityReconciler.serviceradar_uuid?(uid) end)
    |> Enum.with_index()
    |> Enum.group_by(fn {{ip, _uid, _deleted_at}, _index} -> ip end)
    |> Map.new(fn {ip, holders} ->
      {{_ip, uid, _deleted_at}, _index} = Enum.min_by(holders, &holder_rank/1)
      {ip, uid}
    end)
  end

  defp holder_rank({{_ip, _uid, nil}, index}), do: {0, index}

  defp holder_rank({{_ip, uid, deleted_at}, index}),
    do: {1, {Device.address_holder_key(%{uid: uid, deleted_at: deleted_at}), index}}

  def lookup_alias_device_ids_by_ip(ips) do
    case lookup_alias_device_ids_by_ip_strict(ips) do
      {:ok, mappings} ->
        mappings

      {:error, e} ->
        Logger.warning("Bulk IP alias lookup failed: #{inspect(e)}")
        %{}
    end
  end

  defp lookup_alias_device_ids_by_ip_strict(ips) do
    with {:ok, rows} <- alias_holder_rows(ips) do
      {:ok, select_address_holders(rows)}
    end
  end

  defp alias_holder_rows(ips) do
    case Enum.filter(ips, &AliasPolicy.valid_alias_ip?/1) do
      [] ->
        {:ok, []}

      ips ->
        # Several devices can hold a confirmed alias of one address (rows are per device);
        # live holders keep DeviceAliasState.holder_sort/0's order.
        query =
          from(a in DeviceAliasState,
            join: d in Device,
            on: d.uid == a.device_id,
            where:
              a.alias_type == :ip and a.alias_value in ^ips and
                a.state in [:confirmed, :updated],
            order_by: [
              desc: a.last_seen_at,
              desc_nulls_last: a.sighting_count,
              asc: a.device_id
            ],
            select: {a.alias_value, a.device_id, d.deleted_at}
          )

        {:ok, Repo.all(query)}
    end
  rescue
    e -> {:error, e}
  end
end
