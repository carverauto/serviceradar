defmodule ServiceRadar.EventWriter.Processors.Metrics do
  @moduledoc """
  Processor for the dedicated high-rate `metrics.>` stream.

  Non-OTLP metrics use ServiceRadar's canonical protobuf metric envelope. Sysmon,
  SNMP, ICMP, MTR, sweep, rperf, plugin, native add-on, and custom scalar metrics
  are decoded once and persisted through the generic timeseries processor.
  """

  @behaviour ServiceRadar.EventWriter.Processor

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.EventWriter.MetricAlertAdmission
  alias ServiceRadar.EventWriter.PluginDeviceAttribution
  alias ServiceRadar.EventWriter.Processors.Telemetry
  alias ServiceRadar.EventWriter.SignalTelemetry
  alias ServiceRadar.Identity.DeviceLookup
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceSNMPFactWriter
  alias ServiceRadar.Inventory.HostInterfaceWriter
  alias ServiceRadar.Inventory.Identity.Fence
  alias ServiceRadar.Inventory.Identity.Resolver
  alias ServiceRadar.Inventory.Interface
  alias ServiceRadar.Observability.MetricEnvelope
  alias ServiceRadar.Observability.TimeseriesSeriesKey
  alias ServiceRadar.Repo

  require Ash.Query
  require Logger

  @network_counters ~w(network.bytes_recv network.bytes_sent network.packets_recv network.packets_sent)
  @inventory_age_seconds 86_400
  @fenced_pipeline :metrics_processor
  @max_fence_attempts 2

  @impl true
  def table_name, do: "metrics"

  @impl true
  def process_batch(messages) do
    SignalTelemetry.emit(:metrics, :received, length(messages))

    {decoded, rejected} = decode_batch(messages)
    {rows, control_plane} = resolve_devices_for_batch(decoded)
    SignalTelemetry.emit(:metrics, :rejected, rejected)

    if rejected > 0 do
      Logger.warning("Metrics processor rejected non-protobuf metric messages", count: rejected)
    end

    # A non-numeric reading carries value 0.0 only so the protobuf point has a
    # shape at all. Writing it to timeseries_metrics would create a permanently
    # flat series for a version string and feed that to anomaly detection, so
    # the facts table below is the only place it lands.
    numeric_rows = Enum.filter(rows, &numeric_row?/1)
    result = Telemetry.insert_rows(numeric_rows)

    # The SNMP fact snapshot runs AFTER device_id backfill, because a fact is
    # keyed by the canonical device uid and an unresolved reading cannot be
    # written at all, and AFTER the timeseries insert so it can never delay or
    # fail it: losing a metric point is worse than losing a snapshot row the
    # next poll rewrites. It runs whatever the insert returned; a batch that is
    # redelivered rewrites the same facts, which is an idempotent upsert.
    # Telemetry.insert_rows/1 stays unfenced (append-only high-volume telemetry).
    # Both control-plane writers share one Identity.Fence batch lock per attempt
    # pinned at resolution time so healthy batches emit zero per-device telemetry.
    write_control_plane_fenced(control_plane)

    with {:ok, count} <- result do
      SignalTelemetry.emit(:metrics, :written, count)

      # After the insert, so alert evaluation never delays or loses a point. A
      # capacity refusal defers the points to the admission backlog; a genuine
      # failure fails the batch, and its redelivery rewrites the same stored
      # points, which are not admitted twice (see MetricAlertAdmission).
      with :ok <- MetricAlertAdmission.admit(numeric_rows), do: {:ok, count}
    end
  rescue
    e ->
      Logger.error("Metrics batch processing failed: #{inspect(e)}")
      {:error, e}
  end

  @doc """
  Decodes a metric-envelope message batch and emits the per-batch decode
  telemetry, returning `{rows, rejected_count}`.

  This is the DB-free decode half of `process_batch/1`. Decode/completed and
  schema_version are emitted ONCE per `{source, schema_version}` group for the
  whole batch (replacing the old per-message pair of `:telemetry.execute` calls).
  Decode failures are still emitted per message from `parse_message/1`.

  Rows from a wasm plugin that name a plugin-scoped device carry a transient
  `:plugin_assignment_id`, and unattributed host readings carry a transient
  `:agent_host_metric`; pass them through `attribute_device_ids/1` before
  persisting.
  """
  @spec decode_batch([map()]) :: {[map()], non_neg_integer()}
  def decode_batch(messages) do
    {rows, rejected, decode_stats} = build_rows(messages)
    emit_decode_telemetry(decode_stats)
    {rows, rejected}
  end

  @impl true
  def parse_message(message), do: decode_message(message, [])

  # decode_batch/1 marks plugin-scoped device references and agent host readings
  # for attribute_device_ids/1; parse_message/1 keeps returning insert-ready rows.
  defp decode_message(%{data: data, metadata: metadata}, decode_opts) do
    # Per-message decode WITHOUT per-message SUCCESS telemetry. Firing two
    # :telemetry.execute calls for every successfully decoded message dominated
    # EventWriter idle reductions (BatchProcessor_metrics/netflow ~1.05M reds/3s);
    # decode/completed + schema_version are now aggregated once per batch in
    # process_batch/1 (see emit_decode_telemetry/1). Decode *failures* stay
    # per-message — they are rare (a warning is logged when rejected > 0) and need
    # their per-failure source/reason tags.
    started_at = System.monotonic_time()

    case MetricEnvelope.decode_rows_count(data, decode_opts) do
      {:ok, rows, _count} ->
        rows

      {:error, reason} ->
        emit_decode_failed(reason, metadata, started_at)

        Logger.debug("Failed to parse metric protobuf envelope",
          reason: inspect(reason),
          subject: subject(metadata)
        )

        nil
    end
  end

  @doc """
  Whether a decoded row carries a value the timeseries store can hold.

  Public so the split is testable without a database or a metric envelope.
  """
  @spec numeric_row?(map()) :: boolean()
  def numeric_row?(row), do: Map.get(row[:metadata] || %{}, "non_numeric") != "true"

  @doc """
  Resolves canonical device ids on decoded rows before they are persisted.

  A plugin-scoped `device_id` (`<source>:<...>`) from a wasm plugin is mapped to
  the canonical uid through `PluginDeviceAttribution`, and is otherwise kept as
  emitted -- it is never replaced by an IP match. A reading of the reporting
  agent's own host (sysmon) is attributed to the live device that agent is linked
  to. Host interface counters require this link because an index belongs to
  exactly one host. Other unresolved rows can still use the target IP.
  `sr:` uids pass through untouched.

  Lookups run once per batch and are best-effort: a miss or a lookup failure
  keeps the row, and `device_id` stays nil when nothing resolves it. The anomaly
  hot path does not call this.
  """
  @spec attribute_device_ids([map()]) :: [map()]
  def attribute_device_ids(rows) do
    {resolved, _devices, _snmp_entries} = resolve_devices(rows)
    resolved
  end

  defp resolve_devices_for_batch(decoded) do
    {rows, devices, snmp_entries} = resolve_devices(decoded)
    {host_if_rows, host_if_devices} = HostInterfaceWriter.eligible_rows(decoded, devices)
    uids = control_plane_device_ids(Enum.map(snmp_entries, &elem(&1, 0)), host_if_devices)

    control_plane =
      if uids == [] do
        %{snmp_entries: [], host_if_rows: [], host_if_devices: %{}, pins: %{}}
      else
        case pin_control_plane_devices(uids) do
          {:ok, pins} ->
            %{
              snmp_entries: snmp_entries,
              host_if_rows: host_if_rows,
              host_if_devices: host_if_devices,
              pins: pins
            }

          :error ->
            %{snmp_entries: [], host_if_rows: [], host_if_devices: %{}, pins: %{}}
        end
      end

    {rows, control_plane}
  end

  defp pin_control_plane_devices(uids) do
    run_test_hook(:metrics_processor_before_pin)

    case safe_pin_batch(uids) do
      {:ok, pins} ->
        run_test_hook(:metrics_processor_after_pin)
        {:ok, pins}

      :error ->
        :error
    end
  end

  defp safe_pin_batch(uids) do
    {:ok, Fence.pin_batch(uids)}
  rescue
    error ->
      Logger.warning("Metrics control-plane pin failed", error: inspect(error))
      :error
  end

  defp resolve_devices(rows) do
    rows = PluginDeviceAttribution.attribute_metric_rows(rows)
    devices = linked_devices(rows)

    {resolved, snmp_entries} =
      rows |> attribute_agent_host_rows(devices) |> backfill_device_ids()

    {resolved, devices, snmp_entries}
  end

  # A host reading describes the machine the attested agent runs on, so the
  # agent's device link owns its attribution. The host IP is not an identity:
  # a host's management address is often neither the device's primary IP nor a
  # confirmed alias (multi-homed hypervisors, dual-stack nodes, an alias aged to
  # stale), and matching it either loses the reading or lands it on whichever
  # device holds that address. Never follow a tombstoned link.
  defp linked_devices(rows) do
    agent_ids =
      for %{agent_host_metric: true, agent_id: agent_id} <- rows,
          is_binary(agent_id),
          uniq: true,
          do: agent_id

    if agent_ids == [], do: %{}, else: agent_device_uids(agent_ids)
  end

  defp attribute_agent_host_rows(rows, devices) do
    indexes = host_interface_indexes(rows, devices)

    Enum.map(rows, fn
      %{agent_host_metric: true} = row ->
        case Map.get(devices, row.agent_id) do
          uid when is_binary(uid) -> bind_interface(row, uid, indexes)
          nil -> row
        end

      row ->
        row
    end)
  end

  # Older agents sent the kernel name only. Resolve once per batch, before
  # IP backfill, so a reused management address can never bind another host.
  defp host_interface_indexes(rows, devices) do
    pairs =
      for %{agent_host_metric: true, agent_id: id} = row <- rows,
          name = counter_name(row),
          uid = Map.get(devices, id),
          uniq: true,
          do: {uid, name}

    load_interface_indexes(pairs)
  end

  defp counter_name(%{
         metric_type: "sysmon.network",
         metric_name: metric,
         if_index: nil,
         tags: %{"interface" => name}
       })
       when metric in @network_counters and is_binary(name) and name != "", do: name

  defp counter_name(_row), do: nil

  defp load_interface_indexes([]), do: %{}

  defp load_interface_indexes(pairs) do
    {ids, names} = Enum.unzip(pairs)
    now = DateTime.utc_now()
    since = DateTime.shift(now, second: -@inventory_age_seconds)
    actor = SystemActor.system(:metric_envelope_ingestor)

    Interface
    |> Ash.Query.filter(
      device_id in ^ids and if_name in ^names and if_index > 0 and
        timestamp >= ^since and timestamp <= ^now
    )
    |> Ash.Query.select([:device_id, :if_name, :if_index])
    |> Ash.read(actor: actor, page: false)
    |> case do
      {:ok, records} ->
        Enum.group_by(records, &{&1.device_id, &1.if_name}, & &1.if_index)

      {:error, error} ->
        Logger.warning("Host interface attribution failed", error: inspect(error))
        %{}
    end
  end

  defp bind_interface(row, uid, indexes) do
    with name when is_binary(name) <- counter_name(row),
         [index] <- Enum.uniq(Map.get(indexes, {uid, name}, [])) do
      indexed = %{row | if_index: index}
      %{indexed | device_id: uid, series_key: TimeseriesSeriesKey.build(indexed)}
    else
      _ -> %{row | device_id: uid}
    end
  end

  # Lock agent rows FOR SHARE in uid order inside the fenced transaction so a
  # concurrent link repair cannot reassign device_uid between revalidation and
  # HostInterfaceWriter commit. Locking only ocsf_agents avoids taking an
  # out-of-order lock on an unpinned target device row.
  defp locked_agent_device_uids(agent_ids) do
    %{rows: rows} =
      Repo.query!(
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

  defp agent_device_uids(agent_ids) do
    actor = SystemActor.system(:metric_envelope_ingestor)

    Agent
    |> Ash.Query.filter(
      uid in ^agent_ids and not is_nil(device_uid) and is_nil(device.deleted_at)
    )
    |> Ash.Query.select([:uid, :device_uid])
    |> Ash.read(actor: actor, page: false)
    |> case do
      {:ok, agents} ->
        Map.new(agents, &{&1.uid, &1.device_uid})

      {:error, error} ->
        Logger.warning("agent host metric attribution failed", error: inspect(error))
        %{}
    end
  end

  defp backfill_device_ids(rows) do
    ip_keys = for row <- rows, backfill_by_ip?(row), uniq: true, do: ip_lookup_key(row)
    resolved = if ip_keys == [], do: %{}, else: resolve_device_ids(ip_keys)

    {rows, snmp_entries} =
      Enum.map_reduce(rows, [], fn row, snmp_acc ->
        # The same address can appear in a poll and an unlinked host sample in
        # one batch. Check eligibility again before applying any lookup result.
        {updated, source} = apply_ip_backfill(row, resolved)
        cleaned = Map.delete(updated, :agent_host_metric)

        next_acc =
          if DeviceSNMPFactWriter.eligible_row?(cleaned),
            do: [{cleaned, source} | snmp_acc],
            else: snmp_acc

        {cleaned, next_acc}
      end)

    {rows, Enum.reverse(snmp_entries)}
  end

  defp apply_ip_backfill(row, resolved) do
    if backfill_by_ip?(row) do
      key = ip_lookup_key(row)
      {%{row | device_id: Map.get(resolved, key)}, {:ip, key}}
    else
      {row, :explicit}
    end
  end

  defp ip_lookup_key(row), do: {normalize_partition(row[:partition]), row.target_device_ip}

  defp normalize_partition(partition) when is_binary(partition) do
    case String.trim(partition) do
      "" -> "default"
      trimmed -> trimmed
    end
  end

  defp normalize_partition(_partition), do: "default"

  defp backfill_by_ip?(%{agent_host_metric: true, metric_type: "sysmon.network"}), do: false

  defp backfill_by_ip?(%{device_id: nil, target_device_ip: ip} = row) when is_binary(ip),
    do: not web_property_metric?(row)

  defp backfill_by_ip?(_row), do: false

  defp web_property_metric?(row) do
    tags = row[:tags]

    is_map(tags) and is_binary(tags["web_property_id"]) and
      String.trim(tags["web_property_id"]) != ""
  end

  defp resolve_device_ids(ip_keys) do
    actor = SystemActor.system(:metric_envelope_ingestor)

    resolved =
      ip_keys
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.reduce(%{}, fn {partition, ips}, acc ->
        ips
        |> Enum.uniq()
        |> DeviceLookup.batch_lookup_by_ip(
          actor: actor,
          partition: partition,
          include_deleted: true
        )
        |> Enum.reduce(acc, fn
          {ip, %{canonical_device_id: device_id}}, inner
          when is_binary(device_id) and device_id != "" ->
            Map.put(inner, {partition, ip}, device_id)

          _entry, inner ->
            inner
        end)
      end)

    follow_merged_device_ids(resolved, actor)
  rescue
    error ->
      Logger.debug("metric device_id resolution failed", error: inspect(error))
      %{}
  end

  defp follow_merged_device_ids(resolved, _actor) when map_size(resolved) == 0, do: resolved

  defp follow_merged_device_ids(resolved, actor) do
    ids = resolved |> Map.values() |> Enum.uniq()

    merged_ids =
      Device
      |> Ash.Query.for_read(:read, %{include_deleted: true}, actor: actor)
      |> Ash.Query.filter(uid in ^ids and not is_nil(deleted_at) and deleted_reason == "merged")
      |> Ash.Query.select([:uid])
      |> Ash.read!(actor: actor, page: false)
      |> Enum.map(& &1.uid)

    if merged_ids == [] do
      resolved
    else
      redirects =
        Map.new(merged_ids, fn uid ->
          {uid, Resolver.follow_canonical_device_id(uid, actor)}
        end)

      Map.new(resolved, fn {key, uid} -> {key, Map.get(redirects, uid, uid)} end)
    end
  rescue
    error ->
      Logger.debug("metric merged device_id redirect failed", error: inspect(error))
      resolved
  end

  @typedoc false
  @type ip_key :: {String.t(), String.t()}
  @typedoc false
  @type snmp_source :: :explicit | {:ip, ip_key()}
  @typedoc false
  @type snmp_entry :: {map(), snmp_source()}

  @doc false
  @spec split_snmp_entries([snmp_entry()], MapSet.t()) :: {[snmp_entry()], [snmp_entry()]}
  def split_snmp_entries(snmp_entries, excluded_ids) do
    Enum.split_with(snmp_entries, fn {row, _source} ->
      not MapSet.member?(excluded_ids, row.device_id)
    end)
  end

  @doc false
  @spec split_host_devices(%{String.t() => String.t()}, MapSet.t()) ::
          {%{String.t() => String.t()}, %{String.t() => String.t()}}
  def split_host_devices(host_devices, excluded_ids) do
    Map.split_with(host_devices, fn {_agent_id, device_id} ->
      not MapSet.member?(excluded_ids, device_id)
    end)
  end

  @doc false
  @spec apply_stale_snmp_redirects(
          [snmp_entry()],
          %{ip_key() => String.t()},
          %{String.t() => String.t()}
        ) :: [snmp_entry()]
  def apply_stale_snmp_redirects(stale_entries, ip_redirects, explicit_redirects) do
    Enum.flat_map(stale_entries, fn
      {row, {:ip, key}} ->
        case Map.get(ip_redirects, key) do
          uid when is_binary(uid) and uid != "" -> [{%{row | device_id: uid}, {:ip, key}}]
          _ -> []
        end

      {row, :explicit} ->
        [{%{row | device_id: Map.fetch!(explicit_redirects, row.device_id)}, :explicit}]
    end)
  end

  @doc false
  @spec control_plane_device_ids([map()], %{String.t() => String.t()}) :: [String.t()]
  def control_plane_device_ids(snmp_rows, host_devices) do
    snmp_ids = for %{device_id: id} <- snmp_rows, is_binary(id) and id != "", do: id
    host_ids = for id <- Map.values(host_devices), is_binary(id) and id != "", do: id
    Enum.uniq(snmp_ids ++ host_ids)
  end

  defp write_control_plane_fenced(%{
         snmp_entries: snmp_entries,
         host_if_rows: host_if_rows,
         host_if_devices: host_if_devices,
         pins: pins
       }) do
    write_control_plane_attempt(snmp_entries, host_if_rows, host_if_devices, pins, 1)
  rescue
    error ->
      Logger.warning("Metrics control-plane fenced write failed", error: inspect(error))
      :ok
  end

  defp write_control_plane_attempt([], _host_if_rows, host_if_devices, _pins, _attempt)
       when map_size(host_if_devices) == 0, do: :ok

  defp write_control_plane_attempt(snmp_entries, host_if_rows, host_if_devices, pins, attempt) do
    actor = SystemActor.system(:metric_envelope_ingestor)

    if map_size(pins) == 0 do
      :ok
    else
      {live_pins, blocked_ids} = partition_unwritable_pins(pins, actor)
      {live_snmp, blocked_snmp} = split_snmp_entries(snmp_entries, blocked_ids)
      {live_host, blocked_host} = split_host_devices(host_if_devices, blocked_ids)

      {rescued_snmp, rescued_host, withheld_ids} =
        rescue_blocked_bindings(blocked_snmp, blocked_host, blocked_ids, attempt)

      emit_withheld_pins(pins, withheld_ids)

      if map_size(live_pins) == 0 do
        retry_control_plane(rescued_snmp, host_if_rows, rescued_host, attempt)
      else
        execute_fenced_control_plane(
          live_pins,
          live_snmp,
          host_if_rows,
          live_host,
          rescued_snmp,
          rescued_host,
          pins,
          attempt,
          actor
        )
      end
    end
  end

  defp execute_fenced_control_plane(
         live_pins,
         live_snmp,
         host_if_rows,
         live_host,
         rescued_snmp,
         rescued_host,
         all_pins,
         attempt,
         actor
       ) do
    case Fence.fenced_write(live_pins, @fenced_pipeline, fn stale ->
           {ready_snmp, _stale_snmp} = split_snmp_entries(live_snmp, stale)
           {ready_host, _stale_host} = split_host_devices(live_host, stale)

           {bound_snmp, rebound_snmp} = revalidate_snmp_bindings(ready_snmp)
           {bound_host, rebound_host} = revalidate_host_bindings(ready_host)

           if bound_snmp != [] do
             bound_snmp |> Enum.map(&elem(&1, 0)) |> DeviceSNMPFactWriter.write_rows()
           end

           if map_size(bound_host) > 0 do
             HostInterfaceWriter.write_rows(host_if_rows, bound_host)
           end

           {:ok, {rebound_snmp, rebound_host}}
         end) do
      {:ok, {{rebound_snmp, rebound_host}, stale}} ->
        {_ready_snmp, stale_snmp} = split_snmp_entries(live_snmp, stale)
        {_ready_host, stale_host} = split_host_devices(live_host, stale)

        retry_snmp = stale_snmp ++ rebound_snmp
        retry_host = Map.merge(stale_host, rebound_host)

        if attempt >= @max_fence_attempts do
          retry_ids = control_plane_device_ids(Enum.map(retry_snmp, &elem(&1, 0)), retry_host)

          all_pins
          |> Map.take(retry_ids)
          |> Fence.abandon(@fenced_pipeline)
        else
          {reresolved_snmp, dropped_snmp_ids} = reresolve_snmp_entries(retry_snmp, actor)
          {reresolved_host, dropped_host_ids} = reresolve_host_devices(retry_host)

          emit_dropped_retry_pins(MapSet.union(dropped_snmp_ids, dropped_host_ids), actor)

          next_snmp = reresolved_snmp ++ rescued_snmp
          next_host = Map.merge(reresolved_host, rescued_host)
          retry_control_plane(next_snmp, host_if_rows, next_host, attempt)
        end

      {:error, reason} ->
        Logger.warning("Metrics control-plane fenced write aborted",
          pipeline: @fenced_pipeline,
          reason: inspect(reason)
        )

        :ok
    end
  end

  defp retry_control_plane([], _host_if_rows, next_host, _attempt) when map_size(next_host) == 0,
    do: :ok

  defp retry_control_plane(next_snmp, host_if_rows, next_host, attempt) do
    next_uids = control_plane_device_ids(Enum.map(next_snmp, &elem(&1, 0)), next_host)

    case pin_control_plane_devices(next_uids) do
      {:ok, next_pins} ->
        write_control_plane_attempt(
          next_snmp,
          host_if_rows,
          next_host,
          next_pins,
          attempt + 1
        )

      :error ->
        :ok
    end
  end

  defp partition_unwritable_pins(pins, actor) do
    {retained_pins, rest} = Map.split_with(pins, fn {_uid, pin} -> pin == :retained end)
    {absent_pins, present_pins} = Map.split_with(rest, fn {_uid, pin} -> pin == :absent end)
    integer_ids = for {uid, pin} <- present_pins, is_integer(pin), do: uid

    tombstoned_ids = non_merge_tombstone_ids(integer_ids, actor)
    live_pins = Map.drop(present_pins, MapSet.to_list(tombstoned_ids))

    blocked_ids =
      retained_pins
      |> Map.keys()
      |> Kernel.++(Map.keys(absent_pins))
      |> Kernel.++(MapSet.to_list(tombstoned_ids))
      |> MapSet.new()

    {live_pins, blocked_ids}
  end

  # For IP-derived SNMP entries and host-interface agent links whose prior
  # target was retained, tombstoned, or absent, check whether the IP or agent
  # now resolves to a different live device before discarding the observation.
  defp rescue_blocked_bindings([], blocked_host, _blocked_ids, _attempt)
       when map_size(blocked_host) == 0 do
    {[], %{}, MapSet.new()}
  end

  defp rescue_blocked_bindings(_blocked_snmp, _blocked_host, blocked_ids, attempt)
       when attempt >= @max_fence_attempts do
    {[], %{}, blocked_ids}
  end

  defp rescue_blocked_bindings(blocked_snmp, blocked_host, blocked_ids, _attempt) do
    {rescued_snmp, withheld_snmp_ids, changed_snmp_ids} =
      rescue_blocked_snmp(blocked_snmp, blocked_ids)

    {rescued_host, withheld_host_ids, changed_host_ids} =
      rescue_blocked_host(blocked_host, blocked_ids)

    emit_binding_changed(changed_snmp_ids ++ changed_host_ids)

    {rescued_snmp, rescued_host, MapSet.union(withheld_snmp_ids, withheld_host_ids)}
  end

  defp rescue_blocked_snmp([], _blocked_ids), do: {[], MapSet.new(), []}

  defp rescue_blocked_snmp(blocked_snmp, blocked_ids) do
    {explicit_blocked, ip_blocked} =
      Enum.split_with(blocked_snmp, fn
        {_row, :explicit} -> true
        {_row, {:ip, _key}} -> false
      end)

    explicit_withheld = MapSet.new(explicit_blocked, fn {row, _src} -> row.device_id end)

    ip_keys = for {_row, {:ip, key}} <- ip_blocked, uniq: true, do: key
    ip_redirects = if ip_keys == [], do: %{}, else: resolve_device_ids(ip_keys)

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

          _unchanged_or_missing ->
            {acc, MapSet.put(withheld, row.device_id), changed}
        end
      end)

    {Enum.reverse(rescued), MapSet.union(explicit_withheld, withheld_ip_ids), changed_ids}
  end

  defp rescue_blocked_host(blocked_host, _blocked_ids) when map_size(blocked_host) == 0 do
    {%{}, MapSet.new(), []}
  end

  defp rescue_blocked_host(blocked_host, blocked_ids) do
    current_host = blocked_host |> Map.keys() |> agent_device_uids()

    Enum.reduce(blocked_host, {%{}, MapSet.new(), []}, fn {agent_id, old_uid},
                                                          {acc, withheld, changed} ->
      case Map.get(current_host, agent_id) do
        new_uid when is_binary(new_uid) and new_uid != "" and new_uid != old_uid ->
          if MapSet.member?(blocked_ids, new_uid) do
            {acc, MapSet.put(withheld, old_uid), changed}
          else
            {Map.put(acc, agent_id, new_uid), withheld, [old_uid | changed]}
          end

        _unchanged_or_missing ->
          {acc, MapSet.put(withheld, old_uid), changed}
      end
    end)
  end

  defp emit_withheld_pins(pins, withheld_ids) do
    if MapSet.size(withheld_ids) > 0 do
      withheld_pins = Map.take(pins, MapSet.to_list(withheld_ids))
      {remaining, _retained_set} = Fence.take_retained(withheld_pins, @fenced_pipeline)

      emit_retained_reasons(remaining, fn _device_id, pin ->
        if pin == :absent, do: :absent, else: :tombstoned
      end)
    end

    :ok
  end

  defp emit_dropped_retry_pins(dropped_ids, actor) do
    if MapSet.size(dropped_ids) > 0 do
      current_pins = dropped_ids |> MapSet.to_list() |> Fence.pin_batch()
      {remaining, _retained_set} = Fence.take_retained(current_pins, @fenced_pipeline)
      integer_ids = for {uid, pin} <- remaining, is_integer(pin), do: uid
      tombstoned_ids = non_merge_tombstone_ids(integer_ids, actor)

      emit_retained_reasons(remaining, fn device_id, pin ->
        cond do
          pin == :absent -> :absent
          pin == :merged -> :tombstoned
          MapSet.member?(tombstoned_ids, device_id) -> :tombstoned
          true -> :binding_lost
        end
      end)
    end

    :ok
  end

  defp emit_retained_reasons(remaining, _reason_fun) when map_size(remaining) == 0, do: :ok

  defp emit_retained_reasons(remaining, reason_fun) do
    Enum.each(remaining, fn {device_id, pin} ->
      :telemetry.execute(
        [:serviceradar, :identity_fence, :retained],
        %{count: 1},
        %{
          pipeline: @fenced_pipeline,
          device_id: device_id,
          reason: reason_fun.(device_id, pin)
        }
      )
    end)

    Logger.info(
      "identity fence: withheld control-plane write(s) for #{map_size(remaining)} " <>
        "unwritable device(s) (pipeline=#{@fenced_pipeline}): " <>
        Enum.join(Enum.sort(Map.keys(remaining)), ", ")
    )

    :ok
  end

  defp revalidate_snmp_bindings(ready_entries) do
    ip_keys = for {_row, {:ip, key}} <- ready_entries, uniq: true, do: key

    if ip_keys == [] do
      {ready_entries, []}
    else
      current_ips = resolve_device_ids(ip_keys)

      {bound, rebound} =
        Enum.split_with(ready_entries, fn
          {row, {:ip, key}} -> Map.get(current_ips, key) == row.device_id
          {_row, :explicit} -> true
        end)

      emit_binding_changed(Enum.map(rebound, fn {row, _src} -> row.device_id end))
      {bound, rebound}
    end
  end

  defp revalidate_host_bindings(ready_host) when map_size(ready_host) == 0, do: {%{}, %{}}

  defp revalidate_host_bindings(ready_host) do
    current_host = ready_host |> Map.keys() |> locked_agent_device_uids()

    {bound, rebound} =
      Map.split_with(ready_host, fn {agent_id, uid} ->
        Map.get(current_host, agent_id) == uid
      end)

    emit_binding_changed(Map.values(rebound))
    {bound, rebound}
  end

  defp emit_binding_changed([]), do: :ok

  defp emit_binding_changed(device_ids) do
    device_ids
    |> Enum.uniq()
    |> Enum.each(fn device_id ->
      :telemetry.execute(
        [:serviceradar, :identity_fence, :stale],
        %{count: 1},
        %{
          pipeline: @fenced_pipeline,
          device_id: device_id,
          reason: :binding_changed
        }
      )
    end)
  end

  defp non_merge_tombstone_ids([], _actor), do: MapSet.new()

  defp non_merge_tombstone_ids(ids, actor) do
    Device
    |> Ash.Query.for_read(:read, %{include_deleted: true}, actor: actor)
    |> Ash.Query.filter(
      uid in ^ids and not is_nil(deleted_at) and
        (is_nil(deleted_reason) or deleted_reason != "merged")
    )
    |> Ash.Query.select([:uid])
    |> Ash.read!(actor: actor, page: false)
    |> MapSet.new(& &1.uid)
  end

  defp reresolve_snmp_entries([], _actor), do: {[], MapSet.new()}

  defp reresolve_snmp_entries(stale_entries, actor) do
    ip_keys = for {_row, {:ip, key}} <- stale_entries, uniq: true, do: key
    ip_redirects = if ip_keys == [], do: %{}, else: resolve_device_ids(ip_keys)

    explicit_redirects =
      stale_entries
      |> Enum.flat_map(fn
        {row, :explicit} -> [row.device_id]
        {_row, {:ip, _key}} -> []
      end)
      |> Enum.uniq()
      |> Map.new(fn uid -> {uid, Resolver.follow_canonical_device_id(uid, actor)} end)

    dropped_ids =
      Enum.reduce(stale_entries, MapSet.new(), fn
        {row, {:ip, key}}, acc ->
          case Map.get(ip_redirects, key) do
            uid when is_binary(uid) and uid != "" -> acc
            _missing -> MapSet.put(acc, row.device_id)
          end

        {_row, :explicit}, acc ->
          acc
      end)

    {apply_stale_snmp_redirects(stale_entries, ip_redirects, explicit_redirects), dropped_ids}
  end

  defp reresolve_host_devices(stale_host) when map_size(stale_host) == 0, do: {%{}, MapSet.new()}

  defp reresolve_host_devices(stale_host) do
    current_host = stale_host |> Map.keys() |> agent_device_uids()

    dropped_ids =
      Enum.reduce(stale_host, MapSet.new(), fn {agent_id, old_uid}, acc ->
        case Map.get(current_host, agent_id) do
          uid when is_binary(uid) and uid != "" -> acc
          _missing -> MapSet.put(acc, old_uid)
        end
      end)

    {current_host, dropped_ids}
  end

  # Test-only barrier between pinning and the fenced write
  # (Application env :identity_fence_test_hooks). Production leaves it unset.
  defp run_test_hook(event) do
    case Application.get_env(:serviceradar_core, :identity_fence_test_hooks) do
      %{^event => fun} when is_function(fun, 0) -> fun.()
      _ -> :ok
    end
  end

  # Decodes the batch and accumulates per-batch decode telemetry stats grouped by
  # {source, schema_version} so the aggregated events keep accurate tags even when
  # a batch mixes sources/schemas. Duration is measured per message and summed per
  # group; one decode/completed + one schema_version event is emitted per group in
  # process_batch/1.
  defp build_rows(messages) do
    messages
    |> Enum.reduce({[], 0, %{}}, fn message, {timeseries, rejected, stats} ->
      started_at = System.monotonic_time()

      case decode_message(message, plugin_producer: true, agent_host_producer: true) do
        rows when is_list(rows) ->
          duration = System.monotonic_time() - started_at
          stats = accumulate_decode_stats(stats, message, rows, length(rows), duration)
          {Enum.reverse(rows, timeseries), rejected, stats}

        _ ->
          {timeseries, rejected + 1, stats}
      end
    end)
    |> then(fn {timeseries, rejected, stats} ->
      {Enum.reverse(timeseries), rejected, stats}
    end)
  end

  defp accumulate_decode_stats(stats, %{metadata: metadata}, rows, row_count, duration) do
    key = {source(metadata), schema_version(rows)}

    Map.update(
      stats,
      key,
      %{count: 1, rows: row_count, duration: duration},
      fn acc ->
        %{
          count: acc.count + 1,
          rows: acc.rows + row_count,
          duration: acc.duration + duration
        }
      end
    )
  end

  # Per-batch decode telemetry. Emits ONE aggregated decode/completed and ONE
  # schema_version event per distinct {source, schema_version} group in the batch,
  # replacing the old per-message pair of :telemetry.execute calls.
  defp emit_decode_telemetry(stats) do
    Enum.each(stats, fn {{source, schema_version}, agg} ->
      :telemetry.execute(
        [:serviceradar, :metric_envelope, :decode, :completed],
        %{count: agg.count, rows: agg.rows, duration: agg.duration},
        %{source: source, schema_version: schema_version}
      )

      :telemetry.execute(
        [:serviceradar, :metric_envelope, :schema_version],
        %{count: agg.count},
        %{source: source, schema_version: schema_version}
      )
    end)

    :ok
  end

  defp subject(metadata) when is_map(metadata) do
    metadata[:base_subject] || metadata[:subject] || ""
  end

  defp subject(_metadata), do: ""

  defp emit_decode_failed(reason, metadata, started_at) do
    :telemetry.execute(
      [:serviceradar, :metric_envelope, :decode, :failed],
      %{count: 1, duration: System.monotonic_time() - started_at},
      %{
        subject: subject(metadata),
        source: source(metadata),
        reason: reason_tag(reason)
      }
    )

    :ok
  end

  defp schema_version([%{metadata: %{} = metadata} | _]) do
    Map.get(metadata, "schema") || Map.get(metadata, :schema) || "unknown"
  end

  defp schema_version(_rows), do: "unknown"

  defp source(metadata) when is_map(metadata) do
    metadata[:source] || metadata["source"] || subject(metadata)
  end

  defp source(_metadata), do: "unknown"

  defp reason_tag(reason) when is_atom(reason), do: reason
  defp reason_tag(%module{}), do: module
end
