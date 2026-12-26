defmodule ServiceRadar.Inventory.Identity.MergeChainResolver do
  @moduledoc """
  Resolves device merge chains in `platform.merge_audit` to their terminal canonical device.

  Designed for bounded, cycle-safe, unmerge-aware traversal by repair and audit callers
  such as `IdentityStrandedRowRepair`. Unlike `ServiceRadar.Inventory.Identity.Resolver`,
  which follows a single device best-effort across at most 5 hops during online ingest,
  this module:

  - walks batches of starting UIDs one frontier level at a time using bulk queries instead
    of per-device N+1 lookups;
  - tracks visited nodes per chain and returns `{:error, {:cycle_detected, path}}` with
    the repeated node included in traversal order;
  - enforces a positive `max_depth` cap (default `16`) and returns
    `{:error, {:max_depth_exceeded, path}}` when an active chain extends beyond it;
  - follows only merged tombstones (`deleted_at IS NOT NULL AND deleted_reason = 'merged'`)
    and purged UIDs (absent from `platform.ocsf_devices`), never live devices or
    non-merged tombstones;
  - ignores `reason = 'unmerge'` rows and refuses to follow a device's newest merge when a
    matching unmerge row (`reason = 'unmerge'`, `to_device_id = m.from_device_id`,
    `details->>'original_merge_event_id' = m.event_id::text`) reversed it;
  - reports the terminal node's status (`:live | :tombstoned | :purged`) so repair jobs do
    not repoint rows onto a deleted or purged target unknowingly.
  """

  alias ServiceRadar.Repo

  @default_max_depth 16

  @device_statuses_sql """
  SELECT uid,
         deleted_at IS NOT NULL AS is_deleted,
         deleted_reason
  FROM platform.ocsf_devices
  WHERE uid = ANY($1::text[])
  """

  # Matches Resolver.purged_merge_target/2 semantics: pick the newest non-unmerge
  # row per from_device_id, preferring unreversed rows on equal one-second
  # created_at timestamps, and refuse to follow if that newest merge was reversed.
  @active_merge_targets_sql """
  SELECT DISTINCT ON (m.from_device_id)
    m.from_device_id,
    m.to_device_id,
    EXISTS (
      SELECT 1
      FROM platform.merge_audit u
      WHERE u.reason = 'unmerge'
        AND u.to_device_id = m.from_device_id
        AND u.details->>'original_merge_event_id' = m.event_id::text
    ) AS reversed
  FROM platform.merge_audit m
  WHERE m.from_device_id = ANY($1::text[])
    AND m.reason IS DISTINCT FROM 'unmerge'
  ORDER BY m.from_device_id,
           m.created_at DESC NULLS LAST,
           reversed ASC,
           m.event_id DESC
  """

  @type terminal_status :: :live | :tombstoned | :purged

  @type resolution_meta :: %{
          status: terminal_status(),
          hops: pos_integer(),
          path: [String.t()]
        }

  @type walk_result ::
          :unchanged
          | {:ok, String.t(), [String.t()]}
          | {:error, {:cycle_detected, [String.t()]}}
          | {:error, {:max_depth_exceeded, [String.t()]}}
          | {:error, :invalid_device_id | :invalid_max_depth}

  @type resolution ::
          :unchanged
          | {:ok, String.t(), resolution_meta()}
          | {:error, {:cycle_detected, [String.t()]}}
          | {:error, {:max_depth_exceeded, [String.t()]}}
          | {:error, :invalid_device_id | :invalid_max_depth}

  @doc """
  Walk an in-memory `from_uid => to_uid` edge map from `device_id` to its terminal node.

  Checks cycle detection before the depth cap so a cycle closing on the final allowed
  hop is reported as `{:error, {:cycle_detected, path}}` rather than depth exhaustion.
  """
  @spec walk(String.t(), %{optional(String.t()) => String.t()}, keyword()) :: walk_result()
  def walk(device_id, edges, opts \\ []) when is_map(edges) and is_list(opts) do
    with :ok <- validate_device_id(device_id),
         {:ok, max_depth} <- fetch_max_depth(opts) do
      do_walk(device_id, edges, MapSet.new([device_id]), [device_id], 0, max_depth)
    end
  end

  @doc """
  Resolve a single `device_id` against `platform.ocsf_devices` and `platform.merge_audit`.
  """
  @spec resolve(String.t(), keyword()) :: resolution() | {:error, term()}
  def resolve(device_id, opts \\ []) when is_list(opts) do
    case resolve_batch([device_id], opts) do
      {:ok, results} -> Map.fetch!(results, device_id)
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Resolve a batch of device UIDs in bounded frontier rounds.

  Returns `{:ok, %{device_id => resolution}}` or `{:error, reason}` when options are
  invalid or a database query fails.
  """
  @spec resolve_batch([term()], keyword()) ::
          {:ok, %{optional(term()) => resolution()}} | {:error, term()}
  def resolve_batch(device_ids, opts \\ []) when is_list(device_ids) and is_list(opts) do
    with {:ok, max_depth} <- fetch_max_depth(opts) do
      {valid_uids, results} =
        device_ids
        |> Enum.uniq()
        |> Enum.reduce({[], %{}}, fn uid, {valid, acc} ->
          if valid_device_id?(uid) do
            {[uid | valid], acc}
          else
            {valid, Map.put(acc, uid, {:error, :invalid_device_id})}
          end
        end)

      active =
        Map.new(valid_uids, fn uid ->
          {uid, %{current: uid, visited: MapSet.new([uid]), rev_path: [uid], hops: 0}}
        end)

      step(active, results, %{}, %{}, max_depth)
    end
  end

  defp do_walk(current, edges, visited, rev_path, hops, max_depth) do
    case Map.get(edges, current) do
      next when is_binary(next) and next != "" ->
        cond do
          MapSet.member?(visited, next) ->
            {:error, {:cycle_detected, Enum.reverse([next | rev_path])}}

          hops >= max_depth ->
            {:error, {:max_depth_exceeded, Enum.reverse([next | rev_path])}}

          true ->
            do_walk(
              next,
              edges,
              MapSet.put(visited, next),
              [next | rev_path],
              hops + 1,
              max_depth
            )
        end

      _ ->
        if hops == 0 do
          :unchanged
        else
          {:ok, current, Enum.reverse(rev_path)}
        end
    end
  end

  defp step(active, results, _statuses, _edges, _max_depth) when map_size(active) == 0 do
    {:ok, results}
  end

  defp step(active, results, statuses, edges, max_depth) do
    frontier = active |> Map.values() |> Enum.map(& &1.current) |> Enum.uniq()

    with {:ok, statuses} <- ensure_device_statuses(frontier, statuses),
         eligible = Enum.filter(frontier, &followable_status?(Map.fetch!(statuses, &1))),
         {:ok, edges} <- ensure_active_edges(eligible, edges) do
      {next_active, next_results} = advance_active(active, results, statuses, edges, max_depth)
      step(next_active, next_results, statuses, edges, max_depth)
    end
  end

  defp advance_active(active, results, statuses, edges, max_depth) do
    Enum.reduce(active, {%{}, results}, fn {start_uid, state}, {next_active, acc} ->
      status = Map.fetch!(statuses, state.current)
      next = if followable_status?(status), do: Map.get(edges, state.current)

      case next do
        nil ->
          result = finalize_terminal(state, status)
          {next_active, Map.put(acc, start_uid, result)}

        next_uid ->
          advance_state(start_uid, state, next_uid, max_depth, next_active, acc)
      end
    end)
  end

  defp finalize_terminal(%{hops: 0}, _status), do: :unchanged

  defp finalize_terminal(state, status) do
    {:ok, state.current,
     %{
       status: terminal_status(status),
       hops: state.hops,
       path: Enum.reverse(state.rev_path)
     }}
  end

  defp advance_state(start_uid, state, next_uid, max_depth, next_active, acc) do
    cond do
      MapSet.member?(state.visited, next_uid) ->
        path = Enum.reverse([next_uid | state.rev_path])
        {next_active, Map.put(acc, start_uid, {:error, {:cycle_detected, path}})}

      state.hops >= max_depth ->
        path = Enum.reverse([next_uid | state.rev_path])
        {next_active, Map.put(acc, start_uid, {:error, {:max_depth_exceeded, path}})}

      true ->
        updated = %{
          current: next_uid,
          visited: MapSet.put(state.visited, next_uid),
          rev_path: [next_uid | state.rev_path],
          hops: state.hops + 1
        }

        {Map.put(next_active, start_uid, updated), acc}
    end
  end

  defp ensure_device_statuses(frontier, statuses) do
    case Enum.reject(frontier, &Map.has_key?(statuses, &1)) do
      [] ->
        {:ok, statuses}

      missing ->
        case Repo.query(@device_statuses_sql, [missing]) do
          {:ok, %{rows: rows}} ->
            fetched =
              rows
              |> Map.new(fn [uid, is_deleted, deleted_reason] ->
                {uid, classify_device(is_deleted, deleted_reason)}
              end)
              |> then(&Map.merge(Map.new(missing, fn uid -> {uid, :purged} end), &1))

            {:ok, Map.merge(statuses, fetched)}

          {:error, _reason} = error ->
            error
        end
    end
  end

  defp ensure_active_edges(eligible, edges) do
    case Enum.reject(eligible, &Map.has_key?(edges, &1)) do
      [] ->
        {:ok, edges}

      missing ->
        case Repo.query(@active_merge_targets_sql, [missing]) do
          {:ok, %{rows: rows}} ->
            base = Map.new(missing, &{&1, nil})

            fetched =
              Enum.reduce(rows, base, fn [from_uid, to_uid, reversed], acc ->
                target = if not reversed and valid_device_id?(to_uid), do: to_uid
                Map.put(acc, from_uid, target)
              end)

            {:ok, Map.merge(edges, fetched)}

          {:error, _reason} = error ->
            error
        end
    end
  end

  defp classify_device(false, _reason), do: :live
  defp classify_device(true, "merged"), do: :merged_tombstone
  defp classify_device(true, _reason), do: :other_tombstone

  defp followable_status?(:merged_tombstone), do: true
  defp followable_status?(:purged), do: true
  defp followable_status?(_status), do: false

  defp terminal_status(:live), do: :live
  defp terminal_status(:purged), do: :purged
  defp terminal_status(_tombstone), do: :tombstoned

  defp validate_device_id(device_id) do
    if valid_device_id?(device_id), do: :ok, else: {:error, :invalid_device_id}
  end

  defp valid_device_id?(device_id), do: is_binary(device_id) and device_id != ""

  defp fetch_max_depth(opts) do
    case Keyword.get(opts, :max_depth, @default_max_depth) do
      depth when is_integer(depth) and depth > 0 -> {:ok, depth}
      _ -> {:error, :invalid_max_depth}
    end
  end
end
