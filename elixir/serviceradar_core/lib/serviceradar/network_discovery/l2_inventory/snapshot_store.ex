defmodule ServiceRadar.NetworkDiscovery.L2Inventory.SnapshotStore do
  @moduledoc """
  Persists bounded L2 switching inventory snapshots with completed-snapshot
  freshness tracking (`observed_at` and `last_seen_generation`).

  Guarantees:
  - Per-device row caps prevent unbounded CNPG write amplification on core switches.
  - Batched multi-row upserts minimize database round-trips and advance
    `observed_at` / `last_seen_generation` in place for unchanged re-observed rows.
  - Stale / out-of-order generations never overwrite newer attributes or refresh TTL.
  - TTL pruning deletes only rows absent from completed snapshots
    (`last_seen_generation < completed_generation AND observed_at < cutoff`),
    never evicting entries from truncated, failed, or incomplete polls.
  """

  alias ServiceRadar.NetworkDiscovery.L2Inventory.Mac
  alias ServiceRadar.Repo

  require Logger

  @default_caps %{
    vlans: 4_096,
    stp_ports: 4_096,
    arp_entries: 2_048,
    fdb_entries: 4_096,
    lag_members: 1_024
  }

  @all_tables [:vlans, :stp_ports, :arp_entries, :fdb_entries, :lag_members]
  @default_ttl_seconds 86_400
  @batch_chunk_size 200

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
  Ingests a `mapper_l2_inventory` status payload from an edge agent, persisting
  all observed rows and pruning absent expired rows strictly for completed tables.
  """
  @spec ingest_status(map(), keyword()) :: :ok | {:error, term()}
  def ingest_status(status, opts \\ [])

  def ingest_status(%{message: message}, opts) when is_binary(message) do
    case Jason.decode(message) do
      {:ok, %{} = snapshot} ->
        device_uid = to_string(get_val(snapshot, :device_uid, "") || "")
        generation = parse_generation(get_val(snapshot, :generation))

        if device_uid == "" or generation <= 0 do
          {:error, :invalid_l2_snapshot}
        else
          with {:ok, result} <- ingest_snapshot(device_uid, generation, snapshot, opts) do
            if result.completed_tables != [] do
              prune_opts =
                opts
                |> Keyword.put(:complete, true)
                |> Keyword.put(:completed_generation, generation)
                |> Keyword.put(:completed_tables, result.completed_tables)
                |> Keyword.put_new(:now, result.observed_at)

              _ = prune_absent(device_uid, prune_opts)
            end

            :ok
          end
        end

      {:error, reason} ->
        Logger.warning("l2 inventory snapshot decode failed", reason: inspect(reason))
        {:error, {:invalid_json, reason}}
    end
  end

  def ingest_status(_status, _opts), do: :ok

  @doc """
  Ingests a device L2 inventory snapshot map.

  Uses the snapshot's `observed_at` timestamp (falling back to `:now` only when
  absent), honors incoming per-table `truncated` / `failed_tables` flags, and
  defaults missing `complete` to `false` so partial polls can never authorize
  TTL eviction.
  """
  @spec ingest_snapshot(String.t(), integer(), map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def ingest_snapshot(device_uid, generation, snapshot, opts \\ [])
      when is_binary(device_uid) and is_integer(generation) and is_map(snapshot) do
    repo = Keyword.get(opts, :repo, Repo)
    now = Keyword.get(opts, :now, DateTime.utc_now())
    observed_at = parse_timestamp(get_val(snapshot, :observed_at)) || now
    snapshot_complete? = get_val(snapshot, :complete, false) == true

    incoming_truncated = normalize_table_flags(get_val(snapshot, :truncated, %{}))
    incoming_failed = normalize_table_flags(get_val(snapshot, :failed_tables, %{}))

    {vlans, vlans_trunc} = bound_rows(get_list(snapshot, :vlans), :vlans, opts)
    {stp_ports, stp_trunc} = bound_rows(get_list(snapshot, :stp_ports), :stp_ports, opts)
    {arp_entries, arp_trunc} = bound_rows(get_list(snapshot, :arp_entries), :arp_entries, opts)
    {fdb_entries, fdb_trunc} = bound_rows(get_list(snapshot, :fdb_entries), :fdb_entries, opts)
    {lag_members, lag_trunc} = bound_rows(get_list(snapshot, :lag_members), :lag_members, opts)

    truncated = %{
      vlans: vlans_trunc or Map.get(incoming_truncated, :vlans, false),
      stp_ports: stp_trunc or Map.get(incoming_truncated, :stp_ports, false),
      arp_entries: arp_trunc or Map.get(incoming_truncated, :arp_entries, false),
      fdb_entries: fdb_trunc or Map.get(incoming_truncated, :fdb_entries, false),
      lag_members: lag_trunc or Map.get(incoming_truncated, :lag_members, false)
    }

    failed_tables = %{
      vlans: Map.get(incoming_failed, :vlans, false),
      stp_ports: Map.get(incoming_failed, :stp_ports, false),
      arp_entries: Map.get(incoming_failed, :arp_entries, false),
      fdb_entries: Map.get(incoming_failed, :fdb_entries, false),
      lag_members: Map.get(incoming_failed, :lag_members, false)
    }

    completed_tables =
      resolve_completed_tables(snapshot, snapshot_complete?, truncated, failed_tables)

    with :ok <- upsert_vlans(repo, device_uid, generation, observed_at, now, vlans),
         :ok <- upsert_stp_ports(repo, device_uid, generation, observed_at, now, stp_ports),
         :ok <- upsert_arp_entries(repo, device_uid, generation, observed_at, now, arp_entries),
         :ok <- upsert_fdb_entries(repo, device_uid, generation, observed_at, now, fdb_entries),
         :ok <- upsert_lag_members(repo, device_uid, generation, observed_at, now, lag_members) do
      {:ok,
       %{
         device_uid: device_uid,
         generation: generation,
         observed_at: observed_at,
         complete: length(completed_tables) == length(@all_tables),
         completed_tables: completed_tables,
         counts: %{
           vlans: length(vlans),
           stp_ports: length(stp_ports),
           arp_entries: length(arp_entries),
           fdb_entries: length(fdb_entries),
           lag_members: length(lag_members)
         },
         truncated: truncated,
         failed_tables: failed_tables
       }}
    end
  end

  @doc """
  Prunes L2 inventory rows absent from completed snapshots whose
  `last_seen_generation < completed_generation` AND `observed_at < now - ttl_seconds`.

  Refuses to evict any rows unless `complete: true` and a positive
  `completed_generation` are supplied, and skips any table not listed in
  `completed_tables`.
  """
  @spec prune_absent(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def prune_absent(device_uid, opts \\ []) when is_binary(device_uid) do
    complete? = Keyword.get(opts, :complete, false) == true
    completed_generation = Keyword.get(opts, :completed_generation)
    completed_tables = Keyword.get(opts, :completed_tables, @all_tables)

    zero_result = Map.new(@all_tables, &{&1, 0})

    if not complete? or not is_integer(completed_generation) or completed_generation <= 0 do
      {:ok, zero_result}
    else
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

      Enum.reduce_while(tables, {:ok, zero_result}, fn {key, table}, {:ok, acc} ->
        if key in completed_tables do
          sql =
            "DELETE FROM #{table} WHERE device_uid = $1 AND last_seen_generation < $2 AND observed_at < $3"

          case repo.query(sql, [device_uid, completed_generation, cutoff]) do
            {:ok, %{num_rows: deleted}} -> {:cont, {:ok, Map.put(acc, key, deleted)}}
            {:error, reason} -> {:halt, {:error, reason}}
          end
        else
          {:cont, {:ok, acc}}
        end
      end)
    end
  end

  defp upsert_vlans(_repo, _device_uid, _gen, _observed_at, _now, []), do: :ok

  defp upsert_vlans(repo, device_uid, generation, observed_at, now, rows) do
    cols =
      "id, device_uid, vlan_id, name, status, tagged_ports, untagged_ports, " <>
        "unique_mac_count, last_seen_generation, observed_at, metadata, inserted_at, updated_at"

    conflict = """
    ON CONFLICT (device_uid, vlan_id) DO UPDATE SET
      name = CASE WHEN EXCLUDED.name IS DISTINCT FROM platform.device_vlans.name
        THEN EXCLUDED.name ELSE platform.device_vlans.name END,
      status = CASE WHEN EXCLUDED.status IS DISTINCT FROM platform.device_vlans.status
        THEN EXCLUDED.status ELSE platform.device_vlans.status END,
      tagged_ports = CASE WHEN EXCLUDED.tagged_ports IS DISTINCT FROM platform.device_vlans.tagged_ports
        THEN EXCLUDED.tagged_ports ELSE platform.device_vlans.tagged_ports END,
      untagged_ports = CASE WHEN EXCLUDED.untagged_ports IS DISTINCT FROM platform.device_vlans.untagged_ports
        THEN EXCLUDED.untagged_ports ELSE platform.device_vlans.untagged_ports END,
      unique_mac_count = CASE WHEN EXCLUDED.unique_mac_count IS DISTINCT FROM platform.device_vlans.unique_mac_count
        THEN EXCLUDED.unique_mac_count ELSE platform.device_vlans.unique_mac_count END,
      last_seen_generation = EXCLUDED.last_seen_generation,
      observed_at = EXCLUDED.observed_at,
      metadata = CASE WHEN EXCLUDED.metadata IS DISTINCT FROM platform.device_vlans.metadata
        THEN platform.device_vlans.metadata || EXCLUDED.metadata ELSE platform.device_vlans.metadata END,
      updated_at = EXCLUDED.updated_at
    WHERE EXCLUDED.last_seen_generation > platform.device_vlans.last_seen_generation
       OR (EXCLUDED.last_seen_generation = platform.device_vlans.last_seen_generation
           AND EXCLUDED.observed_at >= platform.device_vlans.observed_at)
    """

    deduped = Enum.uniq_by(rows, &get_val(&1, :vlan_id, 0))

    exec_chunked_insert(
      repo,
      "platform.device_vlans",
      cols,
      conflict,
      deduped,
      fn r ->
        [
          device_uid,
          get_val(r, :vlan_id, 0) || 0,
          to_string(get_val(r, :name, "") || ""),
          to_string(get_val(r, :status, "unknown") || "unknown"),
          normalize_string_list(get_val(r, :tagged_ports, [])),
          normalize_string_list(get_val(r, :untagged_ports, [])),
          get_val(r, :unique_mac_count, 0) || 0,
          generation,
          observed_at,
          normalize_map(get_val(r, :metadata, %{})),
          now,
          now
        ]
      end,
      [10]
    )
  end

  defp upsert_stp_ports(_repo, _device_uid, _gen, _observed_at, _now, []), do: :ok

  defp upsert_stp_ports(repo, device_uid, generation, observed_at, now, rows) do
    cols =
      "id, device_uid, instance_id, if_index, if_name, bridge_port, " <>
        "port_role, port_state, path_cost, priority, designated_root, designated_bridge, " <>
        "is_root_bridge, last_seen_generation, observed_at, metadata, inserted_at, updated_at"

    conflict = """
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
      last_seen_generation = EXCLUDED.last_seen_generation,
      observed_at = EXCLUDED.observed_at,
      metadata = platform.device_stp_ports.metadata || EXCLUDED.metadata,
      updated_at = EXCLUDED.updated_at
    WHERE EXCLUDED.last_seen_generation > platform.device_stp_ports.last_seen_generation
       OR (EXCLUDED.last_seen_generation = platform.device_stp_ports.last_seen_generation
           AND EXCLUDED.observed_at >= platform.device_stp_ports.observed_at)
    """

    deduped =
      Enum.uniq_by(rows, fn r ->
        {get_val(r, :instance_id, 0) || 0, to_string(get_val(r, :if_name, "") || "")}
      end)

    exec_chunked_insert(
      repo,
      "platform.device_stp_ports",
      cols,
      conflict,
      deduped,
      fn r ->
        [
          device_uid,
          get_val(r, :instance_id, 0) || 0,
          get_val(r, :if_index),
          to_string(get_val(r, :if_name, "") || ""),
          get_val(r, :bridge_port),
          to_string(get_val(r, :port_role, "unknown") || "unknown"),
          to_string(get_val(r, :port_state, "unknown") || "unknown"),
          get_val(r, :path_cost),
          get_val(r, :priority),
          get_val(r, :designated_root),
          get_val(r, :designated_bridge),
          get_val(r, :is_root_bridge, false) == true,
          generation,
          observed_at,
          normalize_map(get_val(r, :metadata, %{})),
          now,
          now
        ]
      end,
      [15]
    )
  end

  defp upsert_arp_entries(_repo, _device_uid, _gen, _observed_at, _now, []), do: :ok

  defp upsert_arp_entries(repo, device_uid, generation, observed_at, now, rows) do
    cols =
      "id, device_uid, vrf, ip_address, ip_version, mac_address, " <>
        "if_index, if_name, vlan_id, entry_type, " <>
        "last_seen_generation, observed_at, metadata, inserted_at, updated_at"

    conflict = """
    ON CONFLICT (device_uid, vrf, ip_address) DO UPDATE SET
      ip_version = EXCLUDED.ip_version,
      mac_address = EXCLUDED.mac_address,
      if_index = EXCLUDED.if_index,
      if_name = EXCLUDED.if_name,
      vlan_id = EXCLUDED.vlan_id,
      entry_type = EXCLUDED.entry_type,
      last_seen_generation = EXCLUDED.last_seen_generation,
      observed_at = EXCLUDED.observed_at,
      metadata = platform.device_arp_entries.metadata || EXCLUDED.metadata,
      updated_at = EXCLUDED.updated_at
    WHERE EXCLUDED.last_seen_generation > platform.device_arp_entries.last_seen_generation
       OR (EXCLUDED.last_seen_generation = platform.device_arp_entries.last_seen_generation
           AND EXCLUDED.observed_at >= platform.device_arp_entries.observed_at)
    """

    deduped =
      Enum.uniq_by(rows, fn r ->
        {to_string(get_val(r, :vrf, "default") || "default"),
         to_string(get_val(r, :ip_address, "") || "")}
      end)

    exec_chunked_insert(
      repo,
      "platform.device_arp_entries",
      cols,
      conflict,
      deduped,
      fn r ->
        ip = to_string(get_val(r, :ip_address, "") || "")
        ip_version = if String.contains?(ip, ":"), do: 6, else: 4

        [
          device_uid,
          to_string(get_val(r, :vrf, "default") || "default"),
          ip,
          get_val(r, :ip_version, ip_version) || ip_version,
          Mac.canonicalize(get_val(r, :mac_address, "")),
          get_val(r, :if_index),
          get_val(r, :if_name),
          get_val(r, :vlan_id),
          to_string(get_val(r, :entry_type, "unknown") || "unknown"),
          generation,
          observed_at,
          normalize_map(get_val(r, :metadata, %{})),
          now,
          now
        ]
      end,
      [12]
    )
  end

  defp upsert_fdb_entries(_repo, _device_uid, _gen, _observed_at, _now, []), do: :ok

  defp upsert_fdb_entries(repo, device_uid, generation, observed_at, now, rows) do
    cols =
      "id, device_uid, vlan_id, mac_address, if_index, if_name, bridge_port, " <>
        "entry_status, last_seen_generation, observed_at, metadata, inserted_at, updated_at"

    conflict = """
    ON CONFLICT (device_uid, vlan_id, mac_address, if_name) DO UPDATE SET
      if_index = EXCLUDED.if_index,
      bridge_port = EXCLUDED.bridge_port,
      entry_status = EXCLUDED.entry_status,
      last_seen_generation = EXCLUDED.last_seen_generation,
      observed_at = EXCLUDED.observed_at,
      metadata = platform.device_fdb_entries.metadata || EXCLUDED.metadata,
      updated_at = EXCLUDED.updated_at
    WHERE EXCLUDED.last_seen_generation > platform.device_fdb_entries.last_seen_generation
       OR (EXCLUDED.last_seen_generation = platform.device_fdb_entries.last_seen_generation
           AND EXCLUDED.observed_at >= platform.device_fdb_entries.observed_at)
    """

    deduped =
      Enum.uniq_by(rows, fn r ->
        {get_val(r, :vlan_id, 0) || 0, Mac.canonicalize(get_val(r, :mac_address, "")),
         to_string(get_val(r, :if_name, "") || "")}
      end)

    exec_chunked_insert(
      repo,
      "platform.device_fdb_entries",
      cols,
      conflict,
      deduped,
      fn r ->
        [
          device_uid,
          get_val(r, :vlan_id, 0) || 0,
          Mac.canonicalize(get_val(r, :mac_address, "")),
          get_val(r, :if_index),
          to_string(get_val(r, :if_name, "") || ""),
          get_val(r, :bridge_port),
          to_string(get_val(r, :entry_status, "unknown") || "unknown"),
          generation,
          observed_at,
          normalize_map(get_val(r, :metadata, %{})),
          now,
          now
        ]
      end,
      [10]
    )
  end

  defp upsert_lag_members(_repo, _device_uid, _gen, _observed_at, _now, []), do: :ok

  defp upsert_lag_members(repo, device_uid, generation, observed_at, now, rows) do
    cols =
      "id, device_uid, lag_if_index, lag_if_name, member_if_index, member_if_name, " <>
        "lacp_state, oper_state, source, last_seen_generation, observed_at, metadata, " <>
        "inserted_at, updated_at"

    conflict = """
    ON CONFLICT (device_uid, lag_if_name, member_if_name) DO UPDATE SET
      lag_if_index = EXCLUDED.lag_if_index,
      member_if_index = EXCLUDED.member_if_index,
      lacp_state = EXCLUDED.lacp_state,
      oper_state = EXCLUDED.oper_state,
      source = EXCLUDED.source,
      last_seen_generation = EXCLUDED.last_seen_generation,
      observed_at = EXCLUDED.observed_at,
      metadata = platform.interface_lag_members.metadata || EXCLUDED.metadata,
      updated_at = EXCLUDED.updated_at
    WHERE EXCLUDED.last_seen_generation > platform.interface_lag_members.last_seen_generation
       OR (EXCLUDED.last_seen_generation = platform.interface_lag_members.last_seen_generation
           AND EXCLUDED.observed_at >= platform.interface_lag_members.observed_at)
    """

    deduped =
      Enum.uniq_by(rows, fn r ->
        {to_string(get_val(r, :lag_if_name, "") || ""),
         to_string(get_val(r, :member_if_name, "") || "")}
      end)

    exec_chunked_insert(
      repo,
      "platform.interface_lag_members",
      cols,
      conflict,
      deduped,
      fn r ->
        [
          device_uid,
          get_val(r, :lag_if_index),
          to_string(get_val(r, :lag_if_name, "") || ""),
          get_val(r, :member_if_index),
          to_string(get_val(r, :member_if_name, "") || ""),
          to_string(get_val(r, :lacp_state, "unknown") || "unknown"),
          to_string(get_val(r, :oper_state, "unknown") || "unknown"),
          to_string(get_val(r, :source, "snmp") || "snmp"),
          generation,
          observed_at,
          normalize_map(get_val(r, :metadata, %{})),
          now,
          now
        ]
      end,
      [11]
    )
  end

  defp exec_chunked_insert(repo, table, cols, conflict, rows, params_fn, jsonb_positions) do
    jsonb_set = MapSet.new(jsonb_positions)

    rows
    |> Enum.chunk_every(@batch_chunk_size)
    |> Enum.reduce_while(:ok, fn chunk, :ok ->
      {tuples_sql, flat_params, _} =
        Enum.reduce(chunk, {[], [], 1}, fn row, {sql_acc, p_acc, next_idx} ->
          row_params = params_fn.(row)
          arity = length(row_params)

          placeholders =
            row_params
            |> Enum.with_index(1)
            |> Enum.map_join(", ", fn {_val, col_pos} ->
              param_num = next_idx + col_pos - 1

              if MapSet.member?(jsonb_set, col_pos) do
                "$#{param_num}::jsonb"
              else
                "$#{param_num}"
              end
            end)

          tuple = "(gen_random_uuid(), #{placeholders})"
          {[tuple | sql_acc], p_acc ++ row_params, next_idx + arity}
        end)

      values_sql = tuples_sql |> Enum.reverse() |> Enum.join(", ")
      sql = "INSERT INTO #{table} (#{cols}) VALUES #{values_sql} #{conflict}"

      case repo.query(sql, flat_params) do
        {:ok, _} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp resolve_completed_tables(snapshot, snapshot_complete?, truncated, failed_tables) do
    candidates =
      case get_val(snapshot, :completed_tables, :absent) do
        list when is_list(list) ->
          normalize_table_list(list)

        _ ->
          if snapshot_complete?, do: @all_tables, else: []
      end

    Enum.filter(candidates, fn t ->
      not Map.get(truncated, t, false) and not Map.get(failed_tables, t, false)
    end)
  end

  defp normalize_table_list(list) do
    allowed = Map.new(@all_tables, &{Atom.to_string(&1), &1})

    list
    |> Enum.reduce([], fn
      atom, acc when atom in @all_tables ->
        [atom | acc]

      str, acc when is_binary(str) ->
        case Map.fetch(allowed, String.trim(str)) do
          {:ok, key} -> [key | acc]
          :error -> acc
        end

      _, acc ->
        acc
    end)
    |> Enum.reverse()
    |> Enum.uniq()
  end

  defp normalize_table_flags(map) when is_map(map) do
    Enum.reduce(@all_tables, %{}, fn key, acc ->
      val = Map.get(map, key) == true or Map.get(map, Atom.to_string(key)) == true
      Map.put(acc, key, val)
    end)
  end

  defp normalize_table_flags(_), do: %{}

  defp normalize_string_list(list) when is_list(list) do
    list
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&to_string/1)
  end

  defp normalize_string_list(_), do: []

  defp normalize_map(map) when is_map(map), do: map
  defp normalize_map(_), do: %{}

  defp parse_generation(gen) when is_integer(gen), do: gen

  defp parse_generation(gen) when is_binary(gen) do
    case Integer.parse(String.trim(gen)) do
      {int, ""} -> int
      _ -> 0
    end
  end

  defp parse_generation(_), do: 0

  defp parse_timestamp(%DateTime{} = dt), do: dt

  defp parse_timestamp(raw) when is_binary(raw) do
    case DateTime.from_iso8601(raw) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  defp parse_timestamp(_), do: nil

  defp get_list(map, key) do
    case Map.get(map, key) || Map.get(map, Atom.to_string(key)) do
      list when is_list(list) -> list
      _ -> []
    end
  end

  defp get_val(map, key, default \\ nil) do
    case Map.fetch(map, key) do
      {:ok, nil} -> default
      {:ok, val} -> val
      :error -> Map.get(map, Atom.to_string(key), default)
    end
  end
end
