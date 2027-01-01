defmodule ServiceRadar.NetworkDiscovery.L2Inventory.SnapshotStore.Upserts do
  @moduledoc false

  alias ServiceRadar.NetworkDiscovery.L2Inventory.Mac

  @batch_chunk_size 200

  def upsert_vlans(_repo, _device_uid, _gen, _observed_at, _now, []), do: :ok

  def upsert_vlans(repo, device_uid, generation, observed_at, now, rows) do
    cols =
      "id, device_uid, vlan_id, name, status, tagged_ports, untagged_ports, " <>
        "unique_mac_count, last_seen_generation, observed_at, metadata, inserted_at, updated_at"

    deduped = Enum.uniq_by(rows, &get_val(&1, :vlan_id, 0))

    {with_counts, without_counts} =
      Enum.split_with(deduped, fn r -> is_integer(get_opt_int(r, :unique_mac_count)) end)

    row_params = fn r ->
      [
        device_uid,
        get_val(r, :vlan_id, 0) || 0,
        to_string(get_val(r, :name, "") || ""),
        to_string(get_val(r, :status, "unknown") || "unknown"),
        normalize_string_list(get_val(r, :tagged_ports, [])),
        normalize_string_list(get_val(r, :untagged_ports, [])),
        get_opt_int(r, :unique_mac_count) || 0,
        generation,
        observed_at,
        normalize_map(get_val(r, :metadata, %{})),
        now,
        now
      ]
    end

    with :ok <-
           maybe_upsert_vlan_batch(
             repo,
             cols,
             vlan_conflict_sql(true),
             with_counts,
             row_params
           ) do
      maybe_upsert_vlan_batch(
        repo,
        cols,
        vlan_conflict_sql(false),
        without_counts,
        row_params
      )
    end
  end

  defp maybe_upsert_vlan_batch(_repo, _cols, _conflict, [], _row_params), do: :ok

  defp maybe_upsert_vlan_batch(repo, cols, conflict, rows, row_params) do
    exec_chunked_insert(
      repo,
      "platform.device_vlans",
      cols,
      conflict,
      rows,
      row_params,
      [10]
    )
  end

  defp vlan_conflict_sql(update_mac_count?) do
    mac_count_clause =
      if update_mac_count? do
        """
        unique_mac_count = CASE WHEN EXCLUDED.unique_mac_count IS DISTINCT FROM platform.device_vlans.unique_mac_count
          THEN EXCLUDED.unique_mac_count ELSE platform.device_vlans.unique_mac_count END,
        """
      else
        ""
      end

    """
    ON CONFLICT (device_uid, vlan_id) DO UPDATE SET
      name = CASE WHEN EXCLUDED.name IS DISTINCT FROM platform.device_vlans.name
        THEN EXCLUDED.name ELSE platform.device_vlans.name END,
      status = CASE WHEN EXCLUDED.status IS DISTINCT FROM platform.device_vlans.status
        THEN EXCLUDED.status ELSE platform.device_vlans.status END,
      tagged_ports = CASE WHEN EXCLUDED.tagged_ports IS DISTINCT FROM platform.device_vlans.tagged_ports
        THEN EXCLUDED.tagged_ports ELSE platform.device_vlans.tagged_ports END,
      untagged_ports = CASE WHEN EXCLUDED.untagged_ports IS DISTINCT FROM platform.device_vlans.untagged_ports
        THEN EXCLUDED.untagged_ports ELSE platform.device_vlans.untagged_ports END,
      #{mac_count_clause}last_seen_generation = EXCLUDED.last_seen_generation,
      observed_at = EXCLUDED.observed_at,
      metadata = CASE WHEN EXCLUDED.metadata IS DISTINCT FROM platform.device_vlans.metadata
        THEN platform.device_vlans.metadata || EXCLUDED.metadata ELSE platform.device_vlans.metadata END,
      updated_at = EXCLUDED.updated_at
    WHERE EXCLUDED.last_seen_generation > platform.device_vlans.last_seen_generation
       OR (EXCLUDED.last_seen_generation = platform.device_vlans.last_seen_generation
           AND EXCLUDED.observed_at >= platform.device_vlans.observed_at)
    """
  end

  def upsert_stp_ports(_repo, _device_uid, _gen, _observed_at, _now, []), do: :ok

  def upsert_stp_ports(repo, device_uid, generation, observed_at, now, rows) do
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

  def upsert_arp_entries(_repo, _device_uid, _gen, _observed_at, _now, []), do: :ok

  def upsert_arp_entries(repo, device_uid, generation, observed_at, now, rows) do
    cols =
      "id, device_uid, vrf, ip_address, ip_version, mac_address, " <>
        "if_index, if_name, vlan_id, entry_type, " <>
        "last_seen_generation, observed_at, metadata, inserted_at, updated_at"

    conflict = """
    ON CONFLICT (device_uid, vrf, ip_address, if_name) DO UPDATE SET
      ip_version = EXCLUDED.ip_version,
      mac_address = EXCLUDED.mac_address,
      if_index = EXCLUDED.if_index,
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
         to_string(get_val(r, :ip_address, "") || ""), to_string(get_val(r, :if_name, "") || "")}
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
          to_string(get_val(r, :if_name, "") || ""),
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

  def upsert_fdb_entries(_repo, _device_uid, _gen, _observed_at, _now, []), do: :ok

  def upsert_fdb_entries(repo, device_uid, generation, observed_at, now, rows) do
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

  def upsert_lag_members(_repo, _device_uid, _gen, _observed_at, _now, []), do: :ok

  def upsert_lag_members(repo, device_uid, generation, observed_at, now, rows) do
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

              if MapSet.member?(jsonb_set, col_pos),
                do: "$#{param_num}::jsonb",
                else: "$#{param_num}"
            end)

          tuple = "(uuidv7(), #{placeholders})"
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

  defp normalize_string_list(list) when is_list(list) do
    list |> Enum.reject(&is_nil/1) |> Enum.map(&to_string/1)
  end

  defp normalize_string_list(_), do: []

  defp normalize_map(map) when is_map(map), do: map
  defp normalize_map(_), do: %{}

  defp get_opt_int(map, key) do
    case get_val(map, key) do
      v when is_integer(v) and v >= 0 -> v
      _ -> nil
    end
  end

  def get_val(map, key, default \\ nil) do
    case Map.fetch(map, key) do
      {:ok, nil} -> default
      {:ok, val} -> val
      :error -> Map.get(map, Atom.to_string(key), default)
    end
  end
end
