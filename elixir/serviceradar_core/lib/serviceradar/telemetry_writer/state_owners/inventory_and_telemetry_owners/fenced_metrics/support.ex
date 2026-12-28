defmodule ServiceRadar.TelemetryWriter.StateOwners.InventoryAndTelemetryOwners.FencedMetrics.Support do
  @moduledoc """
  Shared pin/tombstone checks, partition-scoped IP resolution, telemetry
  helpers, and default Core/Repo adapters for `FencedMetrics`.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Ash.NotificationQueue
  alias ServiceRadar.Identity.DeviceLookup
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Inventory.DeviceSNMPFactWriter
  alias ServiceRadar.Inventory.Identity.Fence
  alias ServiceRadar.Inventory.Identity.Resolver
  alias ServiceRadar.Inventory.Interface
  alias ServiceRadar.NetworkDiscovery.TopologyProjectionWorker
  alias ServiceRadar.Repo

  require Ash.Expr
  require Ash.Query
  require Logger

  @fenced_pipeline :telemetry_writer_metrics

  @doc "The identity-fence telemetry pipeline atom for telemetry-writer metrics."
  @spec pipeline() :: atom()
  def pipeline, do: @fenced_pipeline

  @doc "Trims `partition`, defaulting nil or blank strings to `\"default\"`."
  @spec normalize_partition(term()) :: String.t()
  def normalize_partition(partition) when is_binary(partition) do
    case String.trim(partition) do
      "" -> "default"
      trimmed -> trimmed
    end
  end

  def normalize_partition(_partition), do: "default"

  @doc "Builds the fencing dependency context from keyword options."
  @spec build_ctx(keyword()) :: map()
  def build_ctx(opts) do
    actor = SystemActor.system(:telemetry_writer_state_owner)
    repo = Keyword.get(opts, :repo, Repo)

    %{
      repo: repo,
      fence_mod: Keyword.get(opts, :fence_mod, Fence),
      device_lookup_fn:
        Keyword.get(opts, :device_lookup_fn, fn ips, partition ->
          DeviceLookup.batch_lookup_by_ip(ips,
            actor: actor,
            partition: partition,
            include_deleted: true
          )
        end),
      follow_canonical_fn:
        Keyword.get(opts, :follow_canonical_fn, fn uid ->
          Resolver.follow_canonical_device_id(uid, actor)
        end),
      agent_lookup_fn:
        Keyword.get(opts, :agent_lookup_fn, fn agent_ids ->
          default_agent_device_uids(agent_ids, actor)
        end),
      locked_agent_lookup_fn:
        Keyword.get(opts, :locked_agent_lookup_fn, fn agent_ids ->
          default_locked_agent_device_uids(agent_ids, repo)
        end),
      write_snmp_fn: Keyword.get(opts, :write_snmp_fn, &DeviceSNMPFactWriter.write_rows/1),
      write_host_fn:
        Keyword.get(opts, :write_host_fn, fn row ->
          default_write_host(row, actor, repo)
        end)
    }
  end

  @spec safe_pin_batch(map(), [String.t()]) :: {:ok, map()} | :error
  def safe_pin_batch(ctx, uids) do
    {:ok, ctx.fence_mod.pin_batch(uids)}
  rescue
    error ->
      Logger.warning("telemetry-writer control-plane pin failed", error: inspect(error))
      :error
  end

  @spec partition_unwritable_pins(map(), map()) :: {map(), MapSet.t()}
  def partition_unwritable_pins(pins, ctx) do
    {retained_pins, rest} = Map.split_with(pins, fn {_uid, pin} -> pin == :retained end)
    {absent_pins, present_pins} = Map.split_with(rest, fn {_uid, pin} -> pin == :absent end)
    integer_ids = for {uid, pin} <- present_pins, is_integer(pin), do: uid

    tombstoned_ids = non_merge_tombstone_ids(integer_ids, ctx.repo)
    live_pins = Map.drop(present_pins, MapSet.to_list(tombstoned_ids))

    blocked_ids =
      retained_pins
      |> Map.keys()
      |> Kernel.++(Map.keys(absent_pins))
      |> Kernel.++(MapSet.to_list(tombstoned_ids))
      |> MapSet.new()

    {live_pins, blocked_ids}
  end

  @spec resolve_device_ids([{String.t(), String.t()}], map()) ::
          %{{String.t(), String.t()} => String.t()}
  def resolve_device_ids(ip_keys, ctx) do
    resolved =
      ip_keys
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.reduce(%{}, fn {partition, ips}, acc ->
        normalized = normalize_partition(partition)

        ips
        |> Enum.uniq()
        |> ctx.device_lookup_fn.(normalized)
        |> Enum.reduce(acc, fn
          {ip, %{canonical_device_id: device_id}}, inner
          when is_binary(device_id) and device_id != "" ->
            Map.put(inner, {normalized, ip}, device_id)

          {ip, device_id}, inner when is_binary(device_id) and device_id != "" ->
            Map.put(inner, {normalized, ip}, device_id)

          _entry, inner ->
            inner
        end)
      end)

    follow_merged_device_ids(resolved, ctx)
  rescue
    error ->
      Logger.debug("telemetry-writer metric device_id resolution failed", error: inspect(error))
      %{}
  end

  defp follow_merged_device_ids(resolved, _ctx) when map_size(resolved) == 0, do: resolved

  defp follow_merged_device_ids(resolved, ctx) do
    ids = resolved |> Map.values() |> Enum.uniq()

    %{rows: rows} =
      ctx.repo.query!(
        """
        SELECT uid
        FROM platform.ocsf_devices
        WHERE uid = ANY($1::text[])
          AND deleted_at IS NOT NULL
          AND deleted_reason = 'merged'
        """,
        [ids]
      )

    merged_ids = Enum.map(rows, fn [uid] -> uid end)

    if merged_ids == [] do
      resolved
    else
      redirects = Map.new(merged_ids, fn uid -> {uid, ctx.follow_canonical_fn.(uid)} end)
      Map.new(resolved, fn {key, uid} -> {key, Map.get(redirects, uid, uid)} end)
    end
  rescue
    error ->
      Logger.debug("telemetry-writer merged device_id redirect failed", error: inspect(error))
      resolved
  end

  @spec non_merge_tombstone_ids([String.t()], module()) :: MapSet.t()
  def non_merge_tombstone_ids([], _repo), do: MapSet.new()

  def non_merge_tombstone_ids(ids, repo) do
    %{rows: rows} =
      repo.query!(
        """
        SELECT uid
        FROM platform.ocsf_devices
        WHERE uid = ANY($1::text[])
          AND deleted_at IS NOT NULL
          AND (deleted_reason IS NULL OR deleted_reason <> 'merged')
        """,
        [ids]
      )

    MapSet.new(rows, fn [uid] -> uid end)
  end

  @spec emit_withheld_pins(map(), MapSet.t(), map()) :: :ok
  def emit_withheld_pins(pins, withheld_ids, ctx) do
    if MapSet.size(withheld_ids) > 0 do
      withheld_pins = Map.take(pins, MapSet.to_list(withheld_ids))
      {remaining, _retained_set} = ctx.fence_mod.take_retained(withheld_pins, @fenced_pipeline)

      emit_retained_reasons(remaining, fn _uid, pin ->
        if pin == :absent, do: :absent, else: :tombstoned
      end)
    end

    :ok
  end

  @spec emit_dropped_retry_pins(MapSet.t(), map()) :: :ok
  def emit_dropped_retry_pins(dropped_ids, ctx) do
    if MapSet.size(dropped_ids) > 0 do
      case safe_pin_batch(ctx, MapSet.to_list(dropped_ids)) do
        {:ok, current_pins} ->
          {remaining, _retained_set} = ctx.fence_mod.take_retained(current_pins, @fenced_pipeline)
          integer_ids = for {uid, pin} <- remaining, is_integer(pin), do: uid
          tombstoned_ids = non_merge_tombstone_ids(integer_ids, ctx.repo)

          emit_retained_reasons(remaining, fn uid, pin ->
            cond do
              pin == :absent -> :absent
              pin == :merged -> :tombstoned
              MapSet.member?(tombstoned_ids, uid) -> :tombstoned
              true -> :binding_lost
            end
          end)

        :error ->
          :ok
      end
    end

    :ok
  end

  defp emit_retained_reasons(remaining, _reason_fun) when map_size(remaining) == 0, do: :ok

  defp emit_retained_reasons(remaining, reason_fun) do
    Enum.each(remaining, fn {device_id, pin} ->
      :telemetry.execute(
        [:serviceradar, :identity_fence, :retained],
        %{count: 1},
        %{pipeline: @fenced_pipeline, device_id: device_id, reason: reason_fun.(device_id, pin)}
      )
    end)
  end

  @spec emit_binding_changed([String.t()]) :: :ok
  def emit_binding_changed([]), do: :ok

  def emit_binding_changed(device_ids) do
    device_ids
    |> Enum.uniq()
    |> Enum.each(fn device_id ->
      :telemetry.execute(
        [:serviceradar, :identity_fence, :stale],
        %{count: 1},
        %{pipeline: @fenced_pipeline, device_id: device_id, reason: :binding_changed}
      )
    end)
  end

  defp default_agent_device_uids(agent_ids, actor) do
    Agent
    |> Ash.Query.filter(
      uid in ^agent_ids and not is_nil(device_uid) and is_nil(device.deleted_at)
    )
    |> Ash.Query.select([:uid, :device_uid])
    |> Ash.read(actor: actor, page: false)
    |> case do
      {:ok, agents} -> Map.new(agents, &{&1.uid, &1.device_uid})
      {:error, _} -> %{}
    end
  end

  defp default_locked_agent_device_uids(agent_ids, repo) do
    %{rows: rows} =
      repo.query!(
        """
        SELECT a.uid, a.device_uid
        FROM platform.ocsf_agents AS a
        JOIN platform.ocsf_devices AS d ON d.uid = a.device_uid
        WHERE a.uid = ANY($1)
          AND a.device_uid IS NOT NULL
          AND d.deleted_at IS NULL
        ORDER BY a.uid ASC
        FOR SHARE OF a
        """,
        [agent_ids]
      )

    Map.new(rows, fn [uid, device_uid] -> {uid, device_uid} end)
  end

  defp default_write_host(row, actor, repo) do
    condition =
      Ash.Expr.expr(
        timestamp < upsert_conflict(:timestamp) and
          (timestamp < ago(5, :minute) or is_nil(if_oper_status) or
             if_oper_status != upsert_conflict(:if_oper_status) or
             if_name != upsert_conflict(:if_name) or
             ((get_path(metadata, ["source"]) in ["sysmon", "state_v1"] or
                 is_nil(if_phys_address)) and
                fragment(
                  "? IS DISTINCT FROM ?",
                  if_phys_address,
                  upsert_conflict(:if_phys_address)
                )) or
             interface_kind != upsert_conflict(:interface_kind)) and
          (get_path(metadata, ["source"]) in ["sysmon", "state_v1"] or
             (if_name == upsert_conflict(:if_name) and if_index == upsert_conflict(:if_index) and
                (upsert_conflict(:interface_kind) == "virtual" or
                   (interface_kind == upsert_conflict(:interface_kind) and
                      (is_nil(if_phys_address) or
                         if_phys_address == upsert_conflict(:if_phys_address))))))
      )

    result =
      repo.within_savepoint("host_interface_writer", fn ->
        Ash.bulk_create([row], Interface, :observe_host,
          actor: actor,
          return_records?: true,
          return_errors?: true,
          stop_on_error?: false,
          upsert_condition: condition
        )
      end)

    case result do
      %Ash.BulkResult{error_count: 0, records: []} ->
        {:ok, 0}

      %Ash.BulkResult{error_count: 0, records: [interface]} ->
        # Identity.Fence owns the transaction. Project the accepted owner only
        # after it commits, so retries and rollbacks cannot enqueue a stale UID.
        NotificationQueue.after_commit(fn ->
          TopologyProjectionWorker.enqueue(:interfaces, [interface])
        end)

        {:ok, 1}

      %Ash.BulkResult{error_count: count, errors: errors} ->
        {:error, {:interface_host_observation_failed, count, errors}}
    end
  end
end
