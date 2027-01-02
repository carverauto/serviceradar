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

  alias ServiceRadar.Inventory.DeviceUidResolver
  alias ServiceRadar.NetworkDiscovery.L2Inventory.SnapshotStore.Upserts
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
  Ingests a JSON-encoded L2 inventory snapshot payload delivered over the
  durable edge-record pipeline, persisting observed rows and pruning absent
  expired rows strictly for completed tables.
  """
  @spec ingest_payload(binary(), keyword()) :: :ok | {:error, term()}
  def ingest_payload(message, opts \\ []) when is_binary(message) do
    case Jason.decode(message) do
      {:ok, %{} = snapshot} ->
        raw_device_uid =
          snapshot |> Upserts.get_val(:device_uid, "") |> to_string() |> String.trim()

        generation = parse_generation(Upserts.get_val(snapshot, :generation))

        if raw_device_uid == "" or generation <= 0 do
          {:error, :invalid_l2_snapshot}
        else
          repo = Keyword.get(opts, :repo, Repo)
          device_uid = DeviceUidResolver.resolve(raw_device_uid, repo: repo)

          with {:ok, result} <- do_ingest_snapshot(device_uid, generation, snapshot, opts) do
            if result.completed_tables != [] do
              prune_opts =
                opts
                |> Keyword.put(:complete, true)
                |> Keyword.put(:completed_generation, generation)
                |> Keyword.put(:completed_tables, result.completed_tables)
                |> Keyword.put_new(:now, result.observed_at)

              _ = prune_absent(result.device_uid, prune_opts)
            end

            :ok
          end
        end

      {:error, reason} ->
        Logger.warning("l2 inventory snapshot decode failed", reason: inspect(reason))
        {:error, {:invalid_json, reason}}
    end
  end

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
    resolved_device_uid = DeviceUidResolver.resolve(device_uid, repo: repo)
    do_ingest_snapshot(resolved_device_uid, generation, snapshot, opts)
  end

  defp do_ingest_snapshot(device_uid, generation, snapshot, opts) do
    repo = Keyword.get(opts, :repo, Repo)
    now = Keyword.get(opts, :now, DateTime.utc_now())
    observed_at = parse_timestamp(Upserts.get_val(snapshot, :observed_at)) || now
    snapshot_complete? = Upserts.get_val(snapshot, :complete, false) == true

    incoming_truncated = normalize_table_flags(Upserts.get_val(snapshot, :truncated, %{}))
    incoming_failed = normalize_table_flags(Upserts.get_val(snapshot, :failed_tables, %{}))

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

    with :ok <- Upserts.upsert_vlans(repo, device_uid, generation, observed_at, now, vlans),
         :ok <-
           Upserts.upsert_stp_ports(repo, device_uid, generation, observed_at, now, stp_ports),
         :ok <-
           Upserts.upsert_arp_entries(repo, device_uid, generation, observed_at, now, arp_entries),
         :ok <-
           Upserts.upsert_fdb_entries(repo, device_uid, generation, observed_at, now, fdb_entries),
         :ok <-
           Upserts.upsert_lag_members(repo, device_uid, generation, observed_at, now, lag_members) do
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

  defp resolve_completed_tables(snapshot, snapshot_complete?, truncated, failed_tables) do
    candidates =
      case Upserts.get_val(snapshot, :completed_tables, :absent) do
        list when is_list(list) -> normalize_table_list(list)
        _ -> if snapshot_complete?, do: @all_tables, else: []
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
end
