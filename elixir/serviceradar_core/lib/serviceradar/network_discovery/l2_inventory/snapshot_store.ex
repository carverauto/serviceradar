defmodule ServiceRadar.NetworkDiscovery.L2Inventory.SnapshotStore do
  @moduledoc """
  Persists bounded L2 switching inventory snapshots with completed-snapshot
  freshness tracking (`observed_at` and `last_seen_generation`).

  Guarantees:
  - Per-device row caps prevent unbounded CNPG write amplification on core switches.
  - Every unchanged row re-observed during a completed poll advances its
    `observed_at` and `last_seen_generation` in place so live entries never
    expire under TTL pruning.
  - TTL pruning deletes only rows absent past the TTL window; truncated or
    incomplete polls never trigger eviction of skipped rows.
  """

  alias ServiceRadar.Repo

  @default_caps %{
    vlans: 4_096,
    stp_ports: 4_096,
    arp_entries: 2_048,
    fdb_entries: 4_096,
    lag_members: 1_024
  }

  @default_ttl_seconds 86_400

  @type table_key :: :vlans | :stp_ports | :arp_entries | :fdb_entries | :lag_members

  @doc "Applies bounded row cap and returns `{capped_rows, truncated?}`."
  @spec bound_rows([map()], table_key(), keyword()) :: {[map()], boolean()}
  def bound_rows(rows, table_key, opts \\ []) when is_list(rows) do
    caps = Keyword.get(opts, :caps, @default_caps)
    cap = Map.get(caps, table_key, Map.fetch!(@default_caps, table_key))

    if length(rows) > cap do
      {Enum.take(rows, cap), true}
    else
      {rows, false}
    end
  end

  @doc """
  Ingests a device L2 inventory snapshot map.

  Advances `observed_at` and `last_seen_generation` for all present rows
  (including unchanged ones), returning counts and truncation telemetry.
  When `complete?: true` (default) and no table was truncated, absent rows older
  than `ttl_seconds` may be safely pruned with `prune_absent/2`.
  """
  @spec ingest_snapshot(String.t(), integer(), map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def ingest_snapshot(device_uid, generation, snapshot, opts \\ [])
      when is_binary(device_uid) and is_integer(generation) and is_map(snapshot) do
    repo = Keyword.get(opts, :repo, Repo)
    now = Keyword.get(opts, :now, DateTime.utc_now())
    complete? = Map.get(snapshot, :complete, Map.get(snapshot, "complete", true)) == true

    {vlans, vlans_trunc} = bound_rows(get_list(snapshot, :vlans), :vlans, opts)
    {stp_ports, stp_trunc} = bound_rows(get_list(snapshot, :stp_ports), :stp_ports, opts)
    {arp_entries, arp_trunc} = bound_rows(get_list(snapshot, :arp_entries), :arp_entries, opts)
    {fdb_entries, fdb_trunc} = bound_rows(get_list(snapshot, :fdb_entries), :fdb_entries, opts)
    {lag_members, lag_trunc} = bound_rows(get_list(snapshot, :lag_members), :lag_members, opts)

    truncated = %{
      vlans: vlans_trunc,
      stp_ports: stp_trunc,
      arp_entries: arp_trunc,
      fdb_entries: fdb_trunc,
      lag_members: lag_trunc
    }

    with :ok <- upsert_vlans(repo, device_uid, generation, now, vlans),
         :ok <- upsert_stp_ports(repo, device_uid, generation, now, stp_ports),
         :ok <- upsert_arp_entries(repo, device_uid, generation, now, arp_entries),
         :ok <- upsert_fdb_entries(repo, device_uid, generation, now, fdb_entries),
         :ok <- upsert_lag_members(repo, device_uid, generation, now, lag_members) do
      {:ok,
       %{
         device_uid: device_uid,
         generation: generation,
         complete: complete? and not Enum.any?(Map.values(truncated)),
         counts: %{
           vlans: length(vlans),
           stp_ports: length(stp_ports),
           arp_entries: length(arp_entries),
           fdb_entries: length(fdb_entries),
           lag_members: length(lag_members)
         },
         truncated: truncated
       }}
    end
  end

  @doc """
  Prunes L2 inventory rows absent from completed snapshots whose `observed_at`
  is strictly older than `now - ttl_seconds`.
  """
  @spec prune_absent(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def prune_absent(device_uid, opts \\ []) when is_binary(device_uid) do
    repo = Keyword.get(opts, :repo, Repo)
    now = Keyword.get(opts, :now, DateTime.utc_now())
    ttl_seconds = Keyword.get(opts, :ttl_seconds, @default_ttl_seconds)
    cutoff = DateTime.shift(now, second: -ttl_seconds)

    tables = [
      vlans: "platform.device_vlans",
      stp_ports: "platform.device_stp_ports",
      arp_entries: "platform.device_arp_entries",
      fdb_entries: "platform.device_fdb_entries",
      lag_members: "platform.interface_lag_members"
    ]

    Enum.reduce_while(tables, {:ok, %{}}, fn {key, table}, {:ok, acc} ->
      sql = "DELETE FROM #{table} WHERE device_uid = $1 AND observed_at < $2"

      case repo.query(sql, [device_uid, cutoff]) do
        {:ok, %{num_rows: deleted}} -> {:cont, {:ok, Map.put(acc, key, deleted)}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  @doc """
  Pure helper demonstrating snapshot retention semantics for in-memory rows:
  advances `observed_at` / `last_seen_generation` for all rows observed on a
  completed poll and evicts only rows absent past `ttl_seconds`.
  """
  @spec reconcile_retention(
          [map()],
          [map()],
          integer(),
          DateTime.t(),
          non_neg_integer(),
          (map() -> term()),
          boolean()
        ) ::
          [map()]
  def reconcile_retention(
        existing,
        observed,
        generation,
        now,
        ttl_seconds,
        key_fn,
        complete? \\ true
      ) do
    observed_by_key = Map.new(observed, fn row -> {key_fn.(row), row} end)
    cutoff = DateTime.shift(now, second: -ttl_seconds)

    updated =
      Enum.flat_map(existing, fn row ->
        key = key_fn.(row)

        case Map.get(observed_by_key, key) do
          nil ->
            if not complete? or DateTime.compare(row.observed_at, cutoff) != :lt do
              [row]
            else
              []
            end

          fresh ->
            [
              row
              |> Map.merge(fresh)
              |> Map.put(:observed_at, now)
              |> Map.put(:last_seen_generation, generation)
            ]
        end
      end)

    existing_keys = MapSet.new(existing, key_fn)

    new_rows =
      observed
      |> Enum.reject(fn row -> MapSet.member?(existing_keys, key_fn.(row)) end)
      |> Enum.map(fn row ->
        row
        |> Map.put(:observed_at, now)
        |> Map.put(:last_seen_generation, generation)
      end)

    updated ++ new_rows
  end

  defp upsert_vlans(_repo, _device_uid, _gen, _now, []), do: :ok

  defp upsert_vlans(repo, device_uid, generation, now, rows) do
    sql = """
    INSERT INTO platform.device_vlans (
      id, device_uid, vlan_id, name, status, tagged_ports, untagged_ports,
      unique_mac_count, last_seen_generation, observed_at, metadata, inserted_at, updated_at
    )
    VALUES (gen_random_uuid(), $1, $2, $3, $4, $5, $6, $7, $8, $9, $10::jsonb, $9, $9)
    ON CONFLICT (device_uid, vlan_id) DO UPDATE SET
      name = EXCLUDED.name,
      status = EXCLUDED.status,
      tagged_ports = EXCLUDED.tagged_ports,
      untagged_ports = EXCLUDED.untagged_ports,
      unique_mac_count = EXCLUDED.unique_mac_count,
      last_seen_generation = GREATEST(EXCLUDED.last_seen_generation, platform.device_vlans.last_seen_generation),
      observed_at = GREATEST(EXCLUDED.observed_at, platform.device_vlans.observed_at),
      metadata = EXCLUDED.metadata,
      updated_at = EXCLUDED.updated_at
    """

    exec_batch(repo, sql, rows, fn r ->
      [
        device_uid,
        get_val(r, :vlan_id, 0),
        to_string(get_val(r, :name, "")),
        to_string(get_val(r, :status, "active")),
        get_val(r, :tagged_ports, []),
        get_val(r, :untagged_ports, []),
        get_val(r, :unique_mac_count, 0),
        generation,
        now,
        Jason.encode!(get_val(r, :metadata, %{}))
      ]
    end)
  end

  defp upsert_stp_ports(_repo, _device_uid, _gen, _now, []), do: :ok

  defp upsert_stp_ports(repo, device_uid, generation, now, rows) do
    sql = """
    INSERT INTO platform.device_stp_ports (
      id, device_uid, instance_id, if_index, if_name, bridge_port,
      port_role, port_state, path_cost, priority, designated_root, designated_bridge,
      is_root_bridge, last_seen_generation, observed_at, metadata, inserted_at, updated_at
    )
    VALUES (gen_random_uuid(), $1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13, $14, $15::jsonb, $14, $14)
    ON CONFLICT (device_uid, instance_id, if_name) DO UPDATE SET
      if_index = EXCLUDED.if_index,
      bridge_port = EXCLUDED.bridge_port,
      port_role = EXCLUDED.port_role,
      port_state = EXCLUDED.port_state,
      path_cost = EXCLUDED.path_cost,
      priority = EXCLUDED.priority,
      designated_root = EXCLUDED.designated_root,
      designated_bridge = EXCLUDED.designated_bridge,
      is_root_bridge = EXCLUDED.is_root_bridge,
      last_seen_generation = GREATEST(EXCLUDED.last_seen_generation, platform.device_stp_ports.last_seen_generation),
      observed_at = GREATEST(EXCLUDED.observed_at, platform.device_stp_ports.observed_at),
      metadata = EXCLUDED.metadata,
      updated_at = EXCLUDED.updated_at
    """

    exec_batch(repo, sql, rows, fn r ->
      [
        device_uid,
        get_val(r, :instance_id, 0),
        get_val(r, :if_index),
        to_string(get_val(r, :if_name, "")),
        get_val(r, :bridge_port),
        to_string(get_val(r, :port_role, "unknown")),
        to_string(get_val(r, :port_state, "unknown")),
        get_val(r, :path_cost),
        get_val(r, :priority),
        get_val(r, :designated_root),
        get_val(r, :designated_bridge),
        get_val(r, :is_root_bridge, false) == true,
        generation,
        now,
        Jason.encode!(get_val(r, :metadata, %{}))
      ]
    end)
  end

  defp upsert_arp_entries(_repo, _device_uid, _gen, _now, []), do: :ok

  defp upsert_arp_entries(repo, device_uid, generation, now, rows) do
    sql = """
    INSERT INTO platform.device_arp_entries (
      id, device_uid, vrf, ip_address, ip_version, mac_address,
      if_index, if_name, vlan_id, entry_type,
      last_seen_generation, observed_at, metadata, inserted_at, updated_at
    )
    VALUES (gen_random_uuid(), $1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12::jsonb, $11, $11)
    ON CONFLICT (device_uid, vrf, ip_address) DO UPDATE SET
      ip_version = EXCLUDED.ip_version,
      mac_address = EXCLUDED.mac_address,
      if_index = EXCLUDED.if_index,
      if_name = EXCLUDED.if_name,
      vlan_id = EXCLUDED.vlan_id,
      entry_type = EXCLUDED.entry_type,
      last_seen_generation = GREATEST(EXCLUDED.last_seen_generation, platform.device_arp_entries.last_seen_generation),
      observed_at = GREATEST(EXCLUDED.observed_at, platform.device_arp_entries.observed_at),
      metadata = EXCLUDED.metadata,
      updated_at = EXCLUDED.updated_at
    """

    exec_batch(repo, sql, rows, fn r ->
      ip = to_string(get_val(r, :ip_address, ""))
      ip_version = if String.contains?(ip, ":"), do: 6, else: 4

      [
        device_uid,
        to_string(get_val(r, :vrf, "default")),
        ip,
        get_val(r, :ip_version, ip_version),
        normalize_mac(get_val(r, :mac_address, "")),
        get_val(r, :if_index),
        get_val(r, :if_name),
        get_val(r, :vlan_id),
        to_string(get_val(r, :entry_type, "dynamic")),
        generation,
        now,
        Jason.encode!(get_val(r, :metadata, %{}))
      ]
    end)
  end

  defp upsert_fdb_entries(_repo, _device_uid, _gen, _now, []), do: :ok

  defp upsert_fdb_entries(repo, device_uid, generation, now, rows) do
    sql = """
    INSERT INTO platform.device_fdb_entries (
      id, device_uid, vlan_id, mac_address, if_index, if_name, bridge_port,
      entry_status, last_seen_generation, observed_at, metadata, inserted_at, updated_at
    )
    VALUES (gen_random_uuid(), $1, $2, $3, $4, $5, $6, $7, $8, $9, $10::jsonb, $9, $9)
    ON CONFLICT (device_uid, vlan_id, mac_address, if_name) DO UPDATE SET
      if_index = EXCLUDED.if_index,
      bridge_port = EXCLUDED.bridge_port,
      entry_status = EXCLUDED.entry_status,
      last_seen_generation = GREATEST(EXCLUDED.last_seen_generation, platform.device_fdb_entries.last_seen_generation),
      observed_at = GREATEST(EXCLUDED.observed_at, platform.device_fdb_entries.observed_at),
      metadata = EXCLUDED.metadata,
      updated_at = EXCLUDED.updated_at
    """

    exec_batch(repo, sql, rows, fn r ->
      [
        device_uid,
        get_val(r, :vlan_id, 0),
        normalize_mac(get_val(r, :mac_address, "")),
        get_val(r, :if_index),
        to_string(get_val(r, :if_name, "")),
        get_val(r, :bridge_port),
        to_string(get_val(r, :entry_status, "learned")),
        generation,
        now,
        Jason.encode!(get_val(r, :metadata, %{}))
      ]
    end)
  end

  defp upsert_lag_members(_repo, _device_uid, _gen, _now, []), do: :ok

  defp upsert_lag_members(repo, device_uid, generation, now, rows) do
    sql = """
    INSERT INTO platform.interface_lag_members (
      id, device_uid, lag_if_index, lag_if_name, member_if_index, member_if_name,
      lacp_state, oper_state, source, last_seen_generation, observed_at, metadata,
      inserted_at, updated_at
    )
    VALUES (gen_random_uuid(), $1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11::jsonb, $10, $10)
    ON CONFLICT (device_uid, lag_if_name, member_if_name) DO UPDATE SET
      lag_if_index = EXCLUDED.lag_if_index,
      member_if_index = EXCLUDED.member_if_index,
      lacp_state = EXCLUDED.lacp_state,
      oper_state = EXCLUDED.oper_state,
      source = EXCLUDED.source,
      last_seen_generation = GREATEST(EXCLUDED.last_seen_generation, platform.interface_lag_members.last_seen_generation),
      observed_at = GREATEST(EXCLUDED.observed_at, platform.interface_lag_members.observed_at),
      metadata = EXCLUDED.metadata,
      updated_at = EXCLUDED.updated_at
    """

    exec_batch(repo, sql, rows, fn r ->
      [
        device_uid,
        get_val(r, :lag_if_index),
        to_string(get_val(r, :lag_if_name, "")),
        get_val(r, :member_if_index),
        to_string(get_val(r, :member_if_name, "")),
        to_string(get_val(r, :lacp_state, "unknown")),
        to_string(get_val(r, :oper_state, "unknown")),
        to_string(get_val(r, :source, "snmp")),
        generation,
        now,
        Jason.encode!(get_val(r, :metadata, %{}))
      ]
    end)
  end

  defp exec_batch(repo, sql, rows, params_fn) do
    Enum.reduce_while(rows, :ok, fn row, :ok ->
      case repo.query(sql, params_fn.(row)) do
        {:ok, _} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp get_list(map, key) do
    case Map.get(map, key) || Map.get(map, Atom.to_string(key)) do
      list when is_list(list) -> list
      _ -> []
    end
  end

  defp get_val(map, key, default \\ nil) do
    case Map.fetch(map, key) do
      {:ok, val} -> val
      :error -> Map.get(map, Atom.to_string(key), default)
    end
  end

  defp normalize_mac(mac) when is_binary(mac), do: mac |> String.trim() |> String.downcase()
  defp normalize_mac(_), do: ""
end
