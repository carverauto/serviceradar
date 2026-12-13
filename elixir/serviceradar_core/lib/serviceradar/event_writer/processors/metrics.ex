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
  alias ServiceRadar.Inventory.DeviceSNMPFactWriter
  alias ServiceRadar.Inventory.HostInterfaceWriter
  alias ServiceRadar.Inventory.Interface
  alias ServiceRadar.Observability.MetricEnvelope
  alias ServiceRadar.Observability.TimeseriesSeriesKey

  require Ash.Query
  require Logger

  @network_counters ~w(network.bytes_recv network.bytes_sent network.packets_recv network.packets_sent)
  @inventory_age_seconds 86_400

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
    DeviceSNMPFactWriter.write_rows(rows)
    HostInterfaceWriter.write_rows(decoded, devices)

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

    ips
    |> DeviceLookup.batch_lookup_by_ip(actor: actor, include_deleted: true)
    |> Enum.reduce(%{}, fn
      {ip, %{canonical_device_id: device_id}}, acc
      when is_binary(device_id) and device_id != "" ->
        Map.put(acc, ip, device_id)

      _entry, acc ->
        acc
    end)
  rescue
    error ->
      Logger.debug("metric device_id resolution failed", error: inspect(error))
      %{}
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
