defmodule ServiceRadar.TelemetryWriter.StateOwners.InventoryAndTelemetryOwners.FencedMetrics do
  @moduledoc """
  Identity-fenced persistence for Rust telemetry-writer `device_snmp_fact` and
  `interface_host_observation` state inputs.

  Mirrors the fencing contract introduced in PR #7896 for
  `ServiceRadar.EventWriter.Processors.Metrics`:

    * Partitions are trimmed, defaulting nil/blank values to `"default"`.
    * Devices are pinned with `Identity.Fence.pin_batch/1` and locked with
      `Identity.Fence.fenced_write/3` before writing. Pin failures fail closed.
    * Non-merge tombstones, `:retained`, and `:absent` targets are withheld
      unless an IP-derived SNMP fact or agent-linked host interface can be
      rescued to a different live device.
    * Inside the fence lock, IP-attributed SNMP facts revalidate against
      partition-scoped `DeviceLookup.batch_lookup_by_ip/2` (following merged
      tombstones to their canonical survivor), and agent-linked host interfaces
      revalidate `platform.ocsf_agents` `FOR SHARE OF a`.
    * Stale or rebound writes retry once (`@max_fence_attempts = 2`) and
      abandon with `:abandoned` telemetry on a second transition.
    * SNMP fact writes flow through `DeviceSNMPFactWriter.write_rows/1`
      (validate-before-dedup, strict `collected_at < EXCLUDED.collected_at`,
      explicit savepoint isolation). Host interface writes flow through
      `Interface` `:observe_host` with `upsert_condition` inside
      `Repo.within_savepoint/2`.
  """

  alias ServiceRadar.TelemetryWriter.StateOwners.InventoryAndTelemetryOwners.FencedMetrics.Support

  require Logger

  @max_fence_attempts 2

  @type ip_key :: {String.t(), String.t()}
  @type snmp_source :: :explicit | {:ip, ip_key()}
  @type snmp_entry :: {map(), snmp_source()}

  @doc "Trims `partition`, defaulting nil or blank strings to `\"default\"`."
  @spec normalize_partition(term()) :: String.t()
  defdelegate normalize_partition(partition), to: Support

  @doc """
  Writes SNMP fact entries (`{DeviceSNMPFactWriter row, source}`) under the
  device identity fence. Returns `{:ok, written_count}`.
  """
  @spec write_snmp_facts([snmp_entry()], keyword()) :: {:ok, non_neg_integer()}
  def write_snmp_facts(entries, opts \\ [])

  def write_snmp_facts([], _opts), do: {:ok, 0}

  def write_snmp_facts(entries, opts) when is_list(entries) do
    ctx = Support.build_ctx(opts)

    normalized =
      Enum.map(entries, fn
        {row, {:ip, {partition, ip}}} -> {row, {:ip, {normalize_partition(partition), ip}}}
        entry -> entry
      end)

    uids = normalized |> Enum.map(fn {row, _src} -> row.device_id end) |> Enum.uniq()

    case Support.safe_pin_batch(ctx, uids) do
      {:ok, pins} -> {:ok, do_write_snmp(normalized, pins, 1, ctx)}
      :error -> {:ok, 0}
    end
  end

  @doc """
  Writes a host interface observation row under the device identity fence,
  revalidating `agent_id` against `platform.ocsf_agents` when `agent_id` is
  present. Returns `{:ok, written_count}` or `{:error, reason}`.
  """
  @spec write_host_interface(map(), String.t() | nil, keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def write_host_interface(row, agent_id, opts \\ []) when is_map(row) do
    ctx = Support.build_ctx(opts)

    case Support.safe_pin_batch(ctx, [row.device_id]) do
      {:ok, pins} -> do_write_host(row, agent_id, pins, 1, ctx)
      :error -> {:ok, 0}
    end
  end

  defp do_write_snmp([], _pins, _attempt, _ctx), do: 0

  defp do_write_snmp(entries, pins, attempt, ctx) when map_size(pins) > 0 do
    {live_pins, blocked_ids} = Support.partition_unwritable_pins(pins, ctx)
    {live_entries, blocked_entries} = split_snmp_entries(entries, blocked_ids)

    {rescued_entries, withheld_ids, changed_ids} =
      rescue_blocked_snmp(blocked_entries, blocked_ids, attempt, ctx)

    Support.emit_binding_changed(changed_ids)
    Support.emit_withheld_pins(pins, withheld_ids, ctx)

    if map_size(live_pins) == 0 do
      retry_snmp(rescued_entries, attempt, ctx)
    else
      execute_fenced_snmp(live_pins, live_entries, rescued_entries, pins, attempt, ctx)
    end
  end

  defp do_write_snmp(_entries, _pins, _attempt, _ctx), do: 0

  defp execute_fenced_snmp(live_pins, live_entries, rescued_entries, all_pins, attempt, ctx) do
    pipeline = Support.pipeline()

    case ctx.fence_mod.fenced_write(live_pins, pipeline, fn stale ->
           {ready_entries, _stale_entries} = split_snmp_entries(live_entries, stale)
           {bound, rebound} = revalidate_snmp_bindings(ready_entries, ctx)

           written =
             if bound == [] do
               0
             else
               rows = Enum.map(bound, &elem(&1, 0))
               :ok = ctx.write_snmp_fn.(rows)
               length(rows)
             end

           {:ok, {rebound, written}}
         end) do
      {:ok, {{rebound, written}, stale}} ->
        {_ready_entries, stale_entries} = split_snmp_entries(live_entries, stale)
        retry_entries = stale_entries ++ rebound

        retry_written =
          if retry_entries == [] do
            retry_snmp(rescued_entries, attempt, ctx)
          else
            handle_snmp_retry(retry_entries, rescued_entries, all_pins, attempt, ctx)
          end

        written + retry_written

      {:error, reason} ->
        Logger.warning("telemetry-writer SNMP fact fenced write aborted",
          pipeline: pipeline,
          reason: inspect(reason)
        )

        0
    end
  end

  defp handle_snmp_retry(retry_entries, _rescued_entries, all_pins, attempt, ctx)
       when attempt >= @max_fence_attempts do
    retry_ids = retry_entries |> Enum.map(fn {row, _src} -> row.device_id end) |> Enum.uniq()
    all_pins |> Map.take(retry_ids) |> ctx.fence_mod.abandon(Support.pipeline())
    0
  end

  defp handle_snmp_retry(retry_entries, rescued_entries, _all_pins, attempt, ctx) do
    {reresolved, dropped_ids} = reresolve_snmp_entries(retry_entries, ctx)
    Support.emit_dropped_retry_pins(dropped_ids, ctx)
    retry_snmp(reresolved ++ rescued_entries, attempt, ctx)
  end

  defp retry_snmp([], _attempt, _ctx), do: 0

  defp retry_snmp(next_entries, attempt, ctx) do
    next_uids = next_entries |> Enum.map(fn {row, _src} -> row.device_id end) |> Enum.uniq()

    case Support.safe_pin_batch(ctx, next_uids) do
      {:ok, next_pins} -> do_write_snmp(next_entries, next_pins, attempt + 1, ctx)
      :error -> 0
    end
  end

  defp do_write_host(row, agent_id, pins, attempt, ctx) do
    {live_pins, blocked_ids} = Support.partition_unwritable_pins(pins, ctx)

    if map_size(live_pins) == 0 do
      handle_blocked_host(row, agent_id, pins, blocked_ids, attempt, ctx)
    else
      execute_fenced_host(row, agent_id, live_pins, pins, attempt, ctx)
    end
  end

  defp handle_blocked_host(row, agent_id, pins, blocked_ids, attempt, ctx) do
    rescued_uid =
      if attempt < @max_fence_attempts and is_binary(agent_id) and agent_id != "" do
        case Map.get(ctx.agent_lookup_fn.([agent_id]), agent_id) do
          uid when is_binary(uid) and uid != "" and uid != row.device_id ->
            if MapSet.member?(blocked_ids, uid), do: nil, else: uid

          _ ->
            nil
        end
      end

    if is_binary(rescued_uid) do
      Support.emit_binding_changed([row.device_id])
      retry_host(%{row | device_id: rescued_uid}, agent_id, attempt, ctx)
    else
      Support.emit_withheld_pins(pins, MapSet.new([row.device_id]), ctx)
      {:ok, 0}
    end
  end

  defp execute_fenced_host(row, agent_id, live_pins, all_pins, attempt, ctx) do
    case ctx.fence_mod.fenced_write(live_pins, Support.pipeline(), fn stale ->
           cond do
             MapSet.member?(stale, row.device_id) ->
               {:ok, {:stale, 0}}

             is_binary(agent_id) and agent_id != "" and
                 Map.get(ctx.locked_agent_lookup_fn.([agent_id]), agent_id) != row.device_id ->
               Support.emit_binding_changed([row.device_id])
               {:ok, {:rebound, 0}}

             true ->
               case ctx.write_host_fn.(row) do
                 {:ok, count} -> {:ok, {:written, count}}
                 {:error, _} = error -> error
               end
           end
         end) do
      {:ok, {{:written, count}, _stale}} ->
        {:ok, count}

      {:ok, {{status, 0}, _stale}} when status in [:stale, :rebound] ->
        handle_host_retry(row, agent_id, all_pins, attempt, ctx)

      {:error, _} = error ->
        error
    end
  end

  defp handle_host_retry(row, _agent_id, all_pins, attempt, ctx)
       when attempt >= @max_fence_attempts do
    all_pins |> Map.take([row.device_id]) |> ctx.fence_mod.abandon(Support.pipeline())
    {:ok, 0}
  end

  defp handle_host_retry(row, agent_id, _all_pins, attempt, ctx) do
    new_uid =
      if is_binary(agent_id) and agent_id != "" do
        Map.get(ctx.agent_lookup_fn.([agent_id]), agent_id)
      else
        ctx.follow_canonical_fn.(row.device_id)
      end

    case new_uid do
      uid when is_binary(uid) and uid != "" ->
        retry_host(%{row | device_id: uid}, agent_id, attempt, ctx)

      _missing ->
        Support.emit_dropped_retry_pins(MapSet.new([row.device_id]), ctx)
        {:ok, 0}
    end
  end

  defp retry_host(next_row, agent_id, attempt, ctx) do
    case Support.safe_pin_batch(ctx, [next_row.device_id]) do
      {:ok, next_pins} -> do_write_host(next_row, agent_id, next_pins, attempt + 1, ctx)
      :error -> {:ok, 0}
    end
  end

  defp rescue_blocked_snmp([], _blocked_ids, _attempt, _ctx), do: {[], MapSet.new(), []}

  defp rescue_blocked_snmp(blocked_entries, _blocked_ids, attempt, _ctx)
       when attempt >= @max_fence_attempts do
    {[], MapSet.new(blocked_entries, fn {row, _src} -> row.device_id end), []}
  end

  defp rescue_blocked_snmp(blocked_entries, blocked_ids, _attempt, ctx) do
    {explicit_blocked, ip_blocked} =
      Enum.split_with(blocked_entries, fn
        {_row, :explicit} -> true
        {_row, {:ip, _key}} -> false
      end)

    explicit_withheld = MapSet.new(explicit_blocked, fn {row, _src} -> row.device_id end)
    ip_keys = for {_row, {:ip, key}} <- ip_blocked, uniq: true, do: key
    ip_redirects = if ip_keys == [], do: %{}, else: Support.resolve_device_ids(ip_keys, ctx)

    {rescued, withheld_ip_ids, changed_ids} =
      Enum.reduce(ip_blocked, {[], MapSet.new(), []}, fn {row, {:ip, key}},
                                                         {acc, withheld, changed} ->
        case Map.get(ip_redirects, key) do
          new_uid when is_binary(new_uid) and new_uid != "" and new_uid != row.device_id ->
            if MapSet.member?(blocked_ids, new_uid) do
              {acc, MapSet.put(withheld, row.device_id), changed}
            else
              {[{%{row | device_id: new_uid}, {:ip, key}} | acc], withheld,
               [row.device_id | changed]}
            end

          _ ->
            {acc, MapSet.put(withheld, row.device_id), changed}
        end
      end)

    {Enum.reverse(rescued), MapSet.union(explicit_withheld, withheld_ip_ids), changed_ids}
  end

  defp revalidate_snmp_bindings(ready_entries, ctx) do
    ip_keys = for {_row, {:ip, key}} <- ready_entries, uniq: true, do: key

    if ip_keys == [] do
      {ready_entries, []}
    else
      current_ips = Support.resolve_device_ids(ip_keys, ctx)

      {bound, rebound} =
        Enum.split_with(ready_entries, fn
          {row, {:ip, key}} -> Map.get(current_ips, key) == row.device_id
          {_row, :explicit} -> true
        end)

      Support.emit_binding_changed(Enum.map(rebound, fn {row, _src} -> row.device_id end))
      {bound, rebound}
    end
  end

  defp reresolve_snmp_entries(stale_entries, ctx) do
    ip_keys = for {_row, {:ip, key}} <- stale_entries, uniq: true, do: key
    ip_redirects = if ip_keys == [], do: %{}, else: Support.resolve_device_ids(ip_keys, ctx)

    explicit_redirects =
      stale_entries
      |> Enum.flat_map(fn
        {row, :explicit} -> [row.device_id]
        {_row, {:ip, _key}} -> []
      end)
      |> Enum.uniq()
      |> Map.new(fn uid -> {uid, ctx.follow_canonical_fn.(uid)} end)

    {reresolved, dropped} =
      Enum.reduce(stale_entries, {[], MapSet.new()}, fn
        {row, {:ip, key}}, {acc, drops} ->
          case Map.get(ip_redirects, key) do
            uid when is_binary(uid) and uid != "" ->
              {[{%{row | device_id: uid}, {:ip, key}} | acc], drops}

            _ ->
              {acc, MapSet.put(drops, row.device_id)}
          end

        {row, :explicit}, {acc, drops} ->
          {[{%{row | device_id: Map.fetch!(explicit_redirects, row.device_id)}, :explicit} | acc],
           drops}
      end)

    {Enum.reverse(reresolved), dropped}
  end

  defp split_snmp_entries(entries, excluded_ids) do
    Enum.split_with(entries, fn {row, _src} -> not MapSet.member?(excluded_ids, row.device_id) end)
  end
end
