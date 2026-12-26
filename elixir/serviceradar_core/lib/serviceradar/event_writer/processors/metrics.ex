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
    {rows, devices} = resolve_devices(decoded)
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
    # so healthy batches emit zero per-device telemetry events.
    write_control_plane_fenced(rows, decoded, devices)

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
    {resolved, _devices} = resolve_devices(rows)
    resolved
  end

  defp resolve_devices(rows) do
    rows = PluginDeviceAttribution.attribute_metric_rows(rows)
    devices = linked_devices(rows)
    resolved = rows |> attribute_agent_host_rows(devices) |> backfill_device_ids()
    {resolved, devices}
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
    ips = for row <- rows, backfill_by_ip?(row), uniq: true, do: row.target_device_ip
    resolved = if ips == [], do: %{}, else: resolve_device_ids(ips)

    Enum.map(rows, fn row ->
      # The same address can appear in a poll and an unlinked host sample in
      # one batch. Check eligibility again before applying any lookup result.
      row
      |> apply_ip_backfill(resolved)
      |> Map.delete(:agent_host_metric)
    end)
  end

  defp apply_ip_backfill(row, resolved) do
    if backfill_by_ip?(row),
      do: %{row | device_id: Map.get(resolved, row.target_device_ip)},
      else: row
  end

  defp backfill_by_ip?(%{agent_host_metric: true, metric_type: "sysmon.network"}), do: false

  defp backfill_by_ip?(%{device_id: nil, target_device_ip: ip} = row) when is_binary(ip),
    do: not web_property_metric?(row)

  defp backfill_by_ip?(_row), do: false

  defp web_property_metric?(row) do
    tags = row[:tags]

    is_map(tags) and is_binary(tags["web_property_id"]) and
      String.trim(tags["web_property_id"]) != ""
  end

  defp resolve_device_ids(ips) do
    actor = SystemActor.system(:metric_envelope_ingestor)

    resolved =
      ips
      |> DeviceLookup.batch_lookup_by_ip(actor: actor, include_deleted: true)
      |> Enum.reduce(%{}, fn
        {ip, %{canonical_device_id: device_id}}, acc
        when is_binary(device_id) and device_id != "" ->
          Map.put(acc, ip, device_id)

        _entry, acc ->
          acc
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

      Map.new(resolved, fn {ip, uid} -> {ip, Map.get(redirects, uid, uid)} end)
    end
  rescue
    error ->
      Logger.debug("metric merged device_id redirect failed", error: inspect(error))
      resolved
  end

  @doc false
  @spec split_snmp_rows([map()], MapSet.t()) :: {[map()], [map()]}
  def split_snmp_rows(snmp_rows, excluded_ids) do
    Enum.split_with(snmp_rows, fn row -> not MapSet.member?(excluded_ids, row[:device_id]) end)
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
  @spec remap_snmp_rows([map()], %{String.t() => String.t()}) :: [map()]
  def remap_snmp_rows(snmp_rows, redirects) do
    Enum.map(snmp_rows, fn row ->
      %{row | device_id: Map.fetch!(redirects, row.device_id)}
    end)
  end

  @doc false
  @spec drop_superseded_snmp_rows([map()], [map()]) :: [map()]
  def drop_superseded_snmp_rows(candidate_rows, []), do: candidate_rows
  def drop_superseded_snmp_rows([], _written_rows), do: []

  def drop_superseded_snmp_rows(candidate_rows, written_rows) do
    newest_written =
      Enum.reduce(written_rows, %{}, fn row, acc ->
        case snmp_fact_key(row) do
          nil -> acc
          key -> record_written_timestamp(acc, key, row[:timestamp])
        end
      end)

    if map_size(newest_written) == 0 do
      candidate_rows
    else
      Enum.filter(candidate_rows, &newer_than_written?(&1, newest_written))
    end
  end

  defp record_written_timestamp(acc, key, %DateTime{} = ts) do
    Map.update(acc, key, ts, fn
      :unknown ->
        :unknown

      %DateTime{} = prev ->
        if DateTime.after?(ts, prev), do: ts, else: prev
    end)
  end

  defp record_written_timestamp(acc, key, _ts), do: Map.put(acc, key, :unknown)

  defp newer_than_written?(row, newest_written) do
    case snmp_fact_key(row) do
      nil ->
        true

      key ->
        case Map.get(newest_written, key) do
          nil ->
            true

          :unknown ->
            false

          %DateTime{} = written_ts ->
            match?(%DateTime{}, row[:timestamp]) and
              DateTime.after?(row[:timestamp], written_ts)
        end
    end
  end

  defp snmp_fact_key(%{device_id: device_id} = row)
       when is_binary(device_id) and device_id != "" do
    metadata = row[:metadata] || %{}
    oid = metadata |> Map.get("oid") |> trimmed()

    if oid == "" do
      nil
    else
      {device_id, oid, metadata |> Map.get("oid_index") |> trimmed()}
    end
  end

  defp snmp_fact_key(_row), do: nil

  defp trimmed(value) when is_binary(value), do: String.trim(value)
  defp trimmed(_value), do: ""

  @doc false
  @spec control_plane_device_ids([map()], %{String.t() => String.t()}) :: [String.t()]
  def control_plane_device_ids(snmp_rows, host_devices) do
    snmp_ids = for %{device_id: id} <- snmp_rows, is_binary(id) and id != "", do: id
    host_ids = for id <- Map.values(host_devices), is_binary(id) and id != "", do: id
    Enum.uniq(snmp_ids ++ host_ids)
  end

  defp write_control_plane_fenced(rows, decoded, devices) do
    snmp_rows = Enum.filter(rows, &snmp_fact_row?/1)
    host_if_rows = Enum.filter(decoded, &host_interface_row?/1)
    host_if_devices = active_host_devices(host_if_rows, devices)

    write_control_plane_attempt(snmp_rows, host_if_rows, host_if_devices, 1, [])
  rescue
    error ->
      Logger.warning("Metrics control-plane fenced write failed", error: inspect(error))
      :ok
  end

  defp write_control_plane_attempt([], _host_if_rows, host_if_devices, _attempt, _written_snmp)
       when map_size(host_if_devices) == 0, do: :ok

  defp write_control_plane_attempt(
         snmp_rows,
         host_if_rows,
         host_if_devices,
         attempt,
         written_snmp
       ) do
    actor = SystemActor.system(:metric_envelope_ingestor)
    uids = control_plane_device_ids(snmp_rows, host_if_devices)

    if uids == [] do
      :ok
    else
      run_test_hook(:metrics_processor_before_pin)
      pins = Fence.pin_batch(uids)
      run_test_hook(:metrics_processor_after_pin)

      {pins, retained} = Fence.take_retained(pins, @fenced_pipeline)
      {pins, dropped_ids} = drop_unwritable_pins(pins, actor)

      {snmp_rows, host_if_devices} =
        drop_devices(snmp_rows, host_if_devices, MapSet.union(retained, dropped_ids))

      if map_size(pins) == 0 do
        :ok
      else
        execute_fenced_control_plane(
          pins,
          snmp_rows,
          host_if_rows,
          host_if_devices,
          attempt,
          written_snmp,
          actor
        )
      end
    end
  end

  defp execute_fenced_control_plane(
         pins,
         snmp_rows,
         host_if_rows,
         host_if_devices,
         attempt,
         written_snmp,
         actor
       ) do
    case Fence.fenced_write(pins, @fenced_pipeline, fn stale ->
           {ready_snmp, _stale_snmp} = split_snmp_rows(snmp_rows, stale)
           {ready_host_devices, _stale_host_devices} = split_host_devices(host_if_devices, stale)

           if ready_snmp != [], do: DeviceSNMPFactWriter.write_rows(ready_snmp)

           if map_size(ready_host_devices) > 0,
             do: HostInterfaceWriter.write_rows(host_if_rows, ready_host_devices)

           {:ok, :written}
         end) do
      {:ok, {:written, stale}} ->
        handle_stale_control_plane(
          stale,
          pins,
          snmp_rows,
          host_if_rows,
          host_if_devices,
          attempt,
          written_snmp,
          actor
        )

      {:error, reason} ->
        Logger.warning("Metrics control-plane fenced write aborted",
          pipeline: @fenced_pipeline,
          reason: inspect(reason)
        )

        :ok
    end
  end

  defp handle_stale_control_plane(
         stale,
         pins,
         snmp_rows,
         host_if_rows,
         host_if_devices,
         attempt,
         written_snmp,
         actor
       ) do
    cond do
      MapSet.size(stale) == 0 ->
        :ok

      attempt < @max_fence_attempts ->
        {ready_snmp, stale_snmp} = split_snmp_rows(snmp_rows, stale)
        {_ready_host, stale_host} = split_host_devices(host_if_devices, stale)
        all_written_snmp = written_snmp ++ ready_snmp

        next_snmp =
          stale_snmp
          |> reresolve_snmp_rows(actor)
          |> drop_superseded_snmp_rows(all_written_snmp)

        next_host = reresolve_host_devices(stale_host)

        write_control_plane_attempt(
          next_snmp,
          host_if_rows,
          next_host,
          attempt + 1,
          all_written_snmp
        )

      true ->
        stale
        |> MapSet.to_list()
        |> then(&Map.take(pins, &1))
        |> Fence.abandon(@fenced_pipeline)
    end
  end

  defp drop_devices(snmp_rows, host_if_devices, excluded) do
    if MapSet.size(excluded) == 0 do
      {snmp_rows, host_if_devices}
    else
      {kept_snmp, _dropped_snmp} = split_snmp_rows(snmp_rows, excluded)
      {kept_host, _dropped_host} = split_host_devices(host_if_devices, excluded)
      {kept_snmp, kept_host}
    end
  end

  defp drop_unwritable_pins(pins, _actor) when map_size(pins) == 0, do: {%{}, MapSet.new()}

  defp drop_unwritable_pins(pins, actor) do
    {absent_pins, present_pins} = Map.split_with(pins, fn {_uid, pin} -> pin == :absent end)
    integer_ids = for {uid, pin} <- present_pins, is_integer(pin), do: uid

    tombstoned_ids = non_merge_tombstone_ids(integer_ids, actor)
    tombstoned_pins = Map.take(present_pins, MapSet.to_list(tombstoned_ids))
    dropped_pins = Map.merge(absent_pins, tombstoned_pins)

    if map_size(dropped_pins) > 0 do
      Enum.each(dropped_pins, fn {device_id, pin} ->
        :telemetry.execute(
          [:serviceradar, :identity_fence, :retained],
          %{count: 1},
          %{
            pipeline: @fenced_pipeline,
            device_id: device_id,
            reason: if(pin == :absent, do: :absent, else: :tombstoned)
          }
        )
      end)

      Logger.info(
        "identity fence: withheld control-plane write(s) for #{map_size(dropped_pins)} " <>
          "unwritable device(s) (pipeline=#{@fenced_pipeline}): " <>
          Enum.join(Enum.sort(Map.keys(dropped_pins)), ", ")
      )
    end

    dropped_ids = dropped_pins |> Map.keys() |> MapSet.new()
    {Map.drop(present_pins, MapSet.to_list(tombstoned_ids)), dropped_ids}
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

  defp reresolve_snmp_rows([], _actor), do: []

  defp reresolve_snmp_rows(stale_snmp, actor) do
    redirects =
      stale_snmp
      |> Enum.map(& &1.device_id)
      |> Enum.uniq()
      |> Map.new(fn uid -> {uid, Resolver.follow_canonical_device_id(uid, actor)} end)

    remap_snmp_rows(stale_snmp, redirects)
  end

  defp reresolve_host_devices(stale_host) when map_size(stale_host) == 0, do: %{}

  defp reresolve_host_devices(stale_host) do
    stale_host |> Map.keys() |> agent_device_uids()
  end

  defp snmp_fact_row?(%{metric_type: "snmp", device_id: device_id} = row)
       when is_binary(device_id) and device_id != "" do
    metadata = row[:metadata] || %{}
    is_binary(metadata["oid"]) and String.trim(metadata["oid"]) != ""
  end

  defp snmp_fact_row?(_row), do: false

  defp host_interface_row?(%{
         agent_host_metric: true,
         agent_id: agent_id,
         device_id: nil,
         if_index: index,
         metric_type: "sysmon.network",
         metric_name: "network.bytes_recv"
       })
       when is_binary(agent_id) and is_integer(index) and index > 0, do: true

  defp host_interface_row?(_row), do: false

  defp active_host_devices([], _devices), do: %{}
  defp active_host_devices(_host_if_rows, devices) when map_size(devices) == 0, do: %{}

  defp active_host_devices(host_if_rows, devices) do
    agent_ids = host_if_rows |> Enum.map(& &1.agent_id) |> Enum.uniq()
    Map.take(devices, agent_ids)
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
