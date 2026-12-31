defmodule ServiceRadar.NetworkDiscovery.MapperResultsIngestor do
  @moduledoc """
  Ingests mapper interface and topology results into CNPG and schedules their
  graph projection.

  The CNPG rows are the authoritative record and are committed here, inside the
  result-ingestion lane's worker budget. The Dgraph topology graph is a
  projection of them, written afterwards by
  `ServiceRadar.NetworkDiscovery.TopologyProjectionWorker`, so a slow graph
  backend delays the graph instead of timing the mapper result out.
  """

  import Ecto.Query

  alias Ash.Error.Changes.InvalidAttribute
  alias Ash.Error.Invalid
  alias Ash.Error.Unknown
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Ash.NotificationQueue
  alias ServiceRadar.Ash.Page
  alias ServiceRadar.Identity.AliasEvents
  alias ServiceRadar.Identity.AliasPolicy
  alias ServiceRadar.Identity.DeviceAliasState
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceFleetOrdinal
  alias ServiceRadar.Inventory.DeviceIdentifier
  alias ServiceRadar.Inventory.DevicePubSub
  alias ServiceRadar.Inventory.Identity.Address
  alias ServiceRadar.Inventory.Identity.BatchResolver
  alias ServiceRadar.Inventory.Identity.DecisionLog
  alias ServiceRadar.Inventory.Identity.Fence
  alias ServiceRadar.Inventory.Identity.Ids
  alias ServiceRadar.Inventory.Identity.InterfaceMacs
  alias ServiceRadar.Inventory.Identity.Mac
  alias ServiceRadar.Inventory.Identity.Registrar
  alias ServiceRadar.Inventory.Identity.Resolver
  alias ServiceRadar.Inventory.IdentityReconciler
  alias ServiceRadar.Inventory.Interface
  alias ServiceRadar.Inventory.InterfaceClassifier
  alias ServiceRadar.Inventory.InterfaceSettings
  alias ServiceRadar.Inventory.MergeAudit
  alias ServiceRadar.Inventory.SourceIdentityDrift
  alias ServiceRadar.Inventory.Sync.AttributeStrength
  alias ServiceRadar.Inventory.Sync.DeviceRecords
  alias ServiceRadar.Inventory.Sync.DeviceWrites
  alias ServiceRadar.Inventory.Sync.Normalize
  alias ServiceRadar.Inventory.Sync.RankedAttributeWrite
  alias ServiceRadar.Inventory.Sync.StateEvents
  alias ServiceRadar.NetworkDiscovery.BmpSessions.Joiner, as: BmpSessionJoiner
  alias ServiceRadar.NetworkDiscovery.DeletedDevicePolls
  alias ServiceRadar.NetworkDiscovery.MapperJob
  alias ServiceRadar.NetworkDiscovery.TopologyGraph
  alias ServiceRadar.NetworkDiscovery.TopologyLink
  alias ServiceRadar.NetworkDiscovery.TopologyProjectionWorker
  alias ServiceRadar.Repo
  alias ServiceRadar.Security.RuntimeFeatureSettingsRuntime

  require Ash.Query
  require Logger

  # Minimum score for a role to be asserted at all; below this the device is
  # "unknown". Deliberately a compile-time constant rather than config: this is a
  # heuristic with fleet-wide reach, and a value that can be turned during an
  # incident would reclassify every device with no review. Note `host` cannot
  # reach it (its terms total 45) -- see the issue on the role heuristic; that is
  # currently harmless because no branch distinguishes "host" from "unknown".
  @role_score_threshold 50
  # Bound on the values bound into one batched IN (...) lookup.
  @batch_lookup_chunk_size 500
  @mapper_ip_source "mapper"
  @identity_successor_reads 8

  @unifi_interface_metadata_keys ~w(
    unifi_api_urls
    unifi_api_names
    controller_url
    controller_name
    site_id
    site_name
    unifi_device_id
  )

  @spec ingest_interfaces(binary() | nil, map()) :: :ok | {:error, term()}
  def ingest_interfaces(message, _status) do
    actor = SystemActor.system(:mapper_interface_ingestor)

    case decode_payload(message) do
      {:ok, updates} ->
        records = build_interface_records(updates)

        resolved_records =
          records |> resolve_device_ids(actor) |> drop_persisted_broadcast_ips()

        if resolved_records == [] do
          Logger.debug("No interfaces to ingest after device ID resolution")

          record_job_runs(updates,
            status: :error,
            source_kind: :interfaces,
            override_interface_count: 0,
            error: "no interfaces discovered"
          )

          :ok
        else
          ingest_fenced_interfaces(resolved_records, updates, actor)
        end

      {:error, reason} ->
        Logger.warning("Mapper interface ingestion failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp ingest_fenced_interfaces(resolved_records, updates, actor) do
    case write_fenced_interfaces(resolved_records, actor) do
      {:ok, written} ->
        dispatch_interface_post_commit(written, updates, resolved_records, actor)
        :ok

      {:partial_error, written, {:exception, exception, stacktrace}} ->
        dispatch_interface_post_commit(written, updates, resolved_records, actor)
        reraise exception, stacktrace

      {:partial_error, written, reason} ->
        dispatch_interface_post_commit(written, updates, resolved_records, actor)
        {:error, reason}

      {:error, reason} ->
        record_job_runs(updates,
          status: :error,
          source_kind: :interfaces,
          override_interface_count: 0,
          error: reason
        )

        # A record whose row another one superseded still names its observer.
        {:error, reason}
    end
  end

  defp dispatch_interface_post_commit(
         %{written_records: written_records, grouped_updates: grouped_updates},
         updates,
         resolved_records,
         actor
       ) do
    if written_records != [] do
      ensure_candidate_devices_safe(candidate_entries(grouped_updates), resolved_records, actor)

      device_ids =
        written_records
        |> Enum.map(& &1.device_id)
        |> Enum.uniq()

      DevicePubSub.broadcast_invalidated(device_ids)
      _ = BmpSessionJoiner.reconcile_for_devices(device_ids)

      TopologyProjectionWorker.enqueue(:interfaces, written_records)

      record_job_runs(written_records,
        status: :success,
        source_kind: :interfaces,
        accepted_counts: extract_job_counts(written_records),
        prefer_accepted_count_jobs: partial_job_ids(updates, written_records)
      )
    end
  end

  defp partial_job_ids(updates, written_records) do
    raw_counts = extract_job_counts(updates)
    persisted_counts = extract_job_counts(written_records)

    persisted_counts
    |> Enum.filter(fn {job_id, persisted} ->
      persisted < Map.get(raw_counts, job_id, 0)
    end)
    |> MapSet.new(&elem(&1, 0))
  end

  @doc false
  @spec remap_interface_records([map()], %{String.t() => String.t()}) :: [map()]
  def remap_interface_records(records, remap) when is_map(remap) and map_size(remap) == 0,
    do: records

  def remap_interface_records(records, remap) when is_list(records) and is_map(remap) do
    Enum.map(records, &remap_interface_record(&1, remap))
  end

  defp remap_interface_record(record, remap) do
    case Map.get(remap, record.device_id) do
      nil ->
        record

      canonical_id when canonical_id == record.device_id ->
        record

      canonical_id ->
        record
        |> Map.put(:device_id, canonical_id)
        |> Map.drop([:classifications, :classification_meta, :classification_source])
    end
  end

  @doc false
  @spec filter_persisted_interfaces([map()], Ash.BulkResult.t()) :: [map()]
  def filter_persisted_interfaces(accepted, %Ash.BulkResult{records: records})
      when is_list(records) do
    persisted_keys = MapSet.new(records, &interface_record_key/1)
    Enum.filter(accepted, &MapSet.member?(persisted_keys, interface_record_key(&1)))
  end

  def filter_persisted_interfaces(_accepted, %Ash.BulkResult{records: nil}), do: []

  defp interface_record_key(record) do
    {
      get_record_value(record, :device_id, "device_id"),
      get_record_value(record, :interface_uid, "interface_uid")
    }
  end

  @doc false
  @spec combine_interface_attempt_results(map(), {:ok, map()} | {:error, term()}) ::
          {:ok, map()} | {:error, term()} | {:partial_error, map(), term()}
  def combine_interface_attempt_results(first, {:ok, second}) do
    {:ok, merge_written_interface_results(first, second)}
  end

  def combine_interface_attempt_results(first, {:error, reason}) do
    if first.written_records == [] do
      {:error, reason}
    else
      {:partial_error, first, reason}
    end
  end

  defp merge_written_interface_results(first, second) do
    %{
      written_records: first.written_records ++ second.written_records,
      grouped_updates: first.grouped_updates ++ second.grouped_updates
    }
  end

  defp empty_written_interface_result do
    %{written_records: [], grouped_updates: []}
  end

  defp write_fenced_interfaces(records, actor) do
    tagged = Enum.map(records, &{&1.device_id, &1})
    write_fenced_interfaces_tagged(tagged, actor, 1, %{})
  end

  defp write_fenced_interfaces_tagged([], _actor, _attempt, _redirect_sources) do
    {:ok, empty_written_interface_result()}
  end

  defp write_fenced_interfaces_tagged(tagged_records, actor, attempt, redirect_sources) do
    pins = Fence.pin_batch(Enum.map(tagged_records, fn {_origin, record} -> record.device_id end))
    run_test_hook(:mapper_interfaces_after_pin)

    {pins, retained} = Fence.take_retained(pins, :mapper_interfaces)
    {pins, absent} = take_absent_pins(pins, :mapper_interfaces)
    withheld = MapSet.union(retained, absent)

    live_tagged =
      Enum.reject(tagged_records, fn {_origin, record} ->
        MapSet.member?(withheld, record.device_id)
      end)

    if live_tagged == [] do
      {:ok, empty_written_interface_result()}
    else
      classified_tagged = classify_tagged_interfaces(live_tagged, actor)

      case fenced_interface_write_tagged(pins, classified_tagged, actor, redirect_sources) do
        {:ok, {written, invalid_redirects, stale_ids}} ->
          abandon_invalid_redirects(invalid_redirects, :mapper_interfaces)

          stale_records =
            live_tagged
            |> Enum.filter(fn {_origin, record} ->
              MapSet.member?(stale_ids, record.device_id)
            end)
            |> Enum.map(&elem(&1, 1))

          retry_stale_interfaces(written, stale_records, stale_ids, pins, actor, attempt)

        {:error, _reason} = error ->
          error
      end
    end
  end

  defp classify_tagged_interfaces(tagged_records, actor) do
    classified =
      tagged_records
      |> Enum.map(&elem(&1, 1))
      |> InterfaceClassifier.classify_interfaces(actor)

    tagged_records
    |> Enum.zip(classified)
    |> Enum.map(fn {{origin_id, _record}, classified_record} ->
      {origin_id, classified_record}
    end)
  end

  defp take_absent_pins(pins, pipeline) do
    {absent, rest} = Map.split_with(pins, fn {_device_id, pin} -> pin == :absent end)
    absent_ids = absent |> Map.keys() |> Enum.sort()

    if absent_ids != [] do
      Enum.each(absent_ids, &Fence.report_stale_target(pipeline, &1, :absent))

      Logger.info(
        "identity fence: withheld write(s) for #{length(absent_ids)} absent " <>
          "device(s) (pipeline=#{pipeline}): " <> Enum.join(absent_ids, ", ")
      )
    end

    {rest, MapSet.new(absent_ids)}
  end

  defp take_purged_pins(pins, previous_live_ids, pipeline, actor) do
    absent_ids = for {uid, :absent} <- pins, do: uid

    if absent_ids == [] do
      {pins, MapSet.new()}
    else
      known_ids =
        DeviceFleetOrdinal
        |> where([ordinal], ordinal.uid in ^absent_ids)
        |> select([ordinal], ordinal.uid)
        |> Repo.all()
        |> Enum.into(previous_live_ids)

      known_ids =
        absent_ids
        |> Enum.reject(&MapSet.member?(known_ids, &1))
        |> BatchResolver.purged_merged_ids(actor)
        |> Enum.into(known_ids)

      {purged, rest} =
        Map.split_with(pins, fn {device_id, pin} ->
          pin == :absent and MapSet.member?(known_ids, device_id)
        end)

      purged_ids = purged |> Map.keys() |> Enum.sort()

      if purged_ids != [] do
        Enum.each(purged_ids, &Fence.report_stale_target(pipeline, &1, :absent))

        Logger.info(
          "identity fence: withheld write(s) for #{length(purged_ids)} purged " <>
            "device(s) (pipeline=#{pipeline}): " <> Enum.join(purged_ids, ", ")
        )
      end

      {rest, MapSet.new(purged_ids)}
    end
  end

  defp fenced_interface_write_tagged(pins, classified_tagged, actor, redirect_sources) do
    run_write = fn ->
      lock_redirect_union(pins, redirect_sources)

      Fence.fenced_write(pins, :mapper_interfaces, fn stale ->
        invalid_redirects = invalid_redirect_sources(redirect_sources, actor)

        fresh_records =
          classified_tagged
          |> Enum.reject(fn {origin_id, record} ->
            MapSet.member?(stale, record.device_id) or
              MapSet.member?(invalid_redirects, origin_id)
          end)
          |> Enum.map(&elem(&1, 1))

        execute_fenced_interface_writes(fresh_records, invalid_redirects, actor)
      end)
    end

    result = run_in_redirect_transaction(redirect_sources, run_write)

    case result do
      {:ok, {{written, invalid_redirects}, stale_ids}} ->
        {:ok, {written, invalid_redirects, stale_ids}}

      {:error, _reason} = error ->
        error
    end
  end

  defp lock_redirect_union(_pins, redirect_sources) when map_size(redirect_sources) == 0, do: :ok

  defp lock_redirect_union(pins, redirect_sources) do
    # Lock target and redirected source rows together in ascending UID order
    # before Fence.fenced_write runs, matching MergeEngine's lock ordering.
    uids =
      (Map.keys(pins) ++ Map.keys(redirect_sources))
      |> Enum.uniq()
      |> Enum.sort()

    _ =
      Repo.all(
        from(d in Device,
          where: d.uid in ^uids,
          order_by: [asc: d.uid],
          lock: "FOR NO KEY UPDATE",
          select: d.uid
        )
      )

    :ok
  end

  defp invalid_redirect_sources(redirect_sources, _actor) when map_size(redirect_sources) == 0,
    do: MapSet.new()

  defp invalid_redirect_sources(redirect_sources, actor) do
    source_ids = Map.keys(redirect_sources)

    locked_sources =
      from(d in Device,
        where: d.uid in ^source_ids and is_nil(d.identity_purged_at),
        select: {d.uid, {d.deleted_at, d.deleted_reason, d.identity_revision}}
      )
      |> Repo.all()
      |> Map.new()

    redirect_sources
    |> Enum.filter(fn {source_id, target_id} ->
      not redirect_still_valid?(Map.get(locked_sources, source_id), source_id, target_id, actor)
    end)
    |> MapSet.new(&elem(&1, 0))
  end

  defp redirect_still_valid?({%DateTime{}, "merged", rev}, source, {target, rev}, actor) do
    direct_merge_target(source, actor) == target
  end

  defp redirect_still_valid?({%DateTime{}, "merged", _}, source_id, target_id, actor)
       when is_binary(target_id) do
    Resolver.follow_canonical_device_id(source_id, actor) == target_id
  end

  defp redirect_still_valid?(_row, _source_id, _target_id, _actor), do: false

  defp run_in_redirect_transaction(redirect_sources, run_write) do
    if map_size(redirect_sources) == 0 do
      run_write.()
    else
      NotificationQueue.transact([Device], fn ->
        case run_write.() do
          {:ok, value} -> value
          {:error, reason} -> Repo.rollback(reason)
        end
      end)
    end
  end

  defp abandon_invalid_redirects(invalid_redirects, pipeline) do
    if MapSet.size(invalid_redirects) > 0 do
      invalid_redirects
      |> Map.new(&{&1, :merged})
      |> Fence.abandon(pipeline)
    end

    :ok
  end

  defp execute_fenced_interface_writes([], invalid_redirects, _actor) do
    {:ok, {empty_written_interface_result(), invalid_redirects}}
  end

  defp execute_fenced_interface_writes(fresh_records, invalid_redirects, actor) do
    :ok = register_interface_macs(fresh_records, actor)
    grouped_updates = grouped_alias_updates(fresh_records)
    :ok = persist_role_metadata(grouped_updates, actor)
    :ok = persist_alias_events(grouped_updates, actor)

    # A newer observation can suppress an upsert without a bulk error.
    # Only rows returned by the database can drive post-commit work.
    case insert_interfaces_bulk(fresh_records, actor) do
      {:ok, persisted_records} ->
        written = %{
          written_records: persisted_records,
          grouped_updates: grouped_alias_updates(persisted_records)
        }

        {:ok, {written, invalid_redirects}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp insert_interfaces_bulk(records, actor) do
    {prepared_records, opts} = prepare_bulk_records(records, Interface, actor)
    bulk_result = Ash.bulk_create(prepared_records, Interface, :observe_mapper, opts)

    case handle_bulk_result(bulk_result, prepared_records, "interfaces") do
      {:ok, %{accepted: accepted}} ->
        {:ok, filter_persisted_interfaces(accepted, bulk_result)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp retry_stale_interfaces(written, [], _stale_ids, _pins, _actor, _attempt),
    do: {:ok, written}

  defp retry_stale_interfaces(written, stale_records, stale_ids, _pins, actor, 1) do
    second_result = run_retry_interfaces(stale_records, stale_ids, actor)
    combine_interface_attempt_results(written, second_result)
  rescue
    exception ->
      if written.written_records == [] do
        reraise exception, __STACKTRACE__
      else
        {:partial_error, written, {:exception, exception, __STACKTRACE__}}
      end
  end

  defp retry_stale_interfaces(written, _stale_records, stale_ids, pins, _actor, _attempt) do
    pins
    |> Map.take(MapSet.to_list(stale_ids))
    |> Fence.abandon(:mapper_interfaces)

    {:ok, written}
  end

  defp run_retry_interfaces(stale_records, stale_ids, actor) do
    remap =
      stale_ids
      |> MapSet.to_list()
      |> Map.new(&{&1, Resolver.follow_canonical_device_id(&1, actor)})

    redirect_sources =
      Map.reject(remap, fn {source_id, target_id} -> source_id == target_id end)

    run_test_hook(:mapper_interfaces_before_retry_pin)

    tagged_retried =
      stale_records
      |> Enum.map(fn record -> {record.device_id, remap_interface_record(record, remap)} end)
      |> drop_persisted_broadcast_ips_tagged()

    write_fenced_interfaces_tagged(tagged_retried, actor, 2, redirect_sources)
  end

  defp drop_persisted_broadcast_ips_tagged(tagged_records) do
    dropped =
      tagged_records
      |> Enum.map(&elem(&1, 1))
      |> drop_persisted_broadcast_ips()

    tagged_records
    |> Enum.zip(dropped)
    |> Enum.map(fn {{origin_id, _record}, record} -> {origin_id, record} end)
  end

  # Test-only barriers after pinning and before the retry pin
  # (Application env :identity_fence_test_hooks). Production leaves it unset.
  defp run_test_hook(event) do
    case Application.get_env(:serviceradar_core, :identity_fence_test_hooks) do
      %{^event => fun} when is_function(fun, 0) -> fun.()
      _ -> :ok
    end
  end

  # Record the MACs each device reports on its OWN interfaces, as :interface_mac
  # identifiers. Corroboration only -- :interface_mac is absent from
  # Ids.identifier_priority/0, so it never resolves an update or identifies a
  # device. It exists so AliasGuard can tell "another address of this chassis"
  # from "different hardware"; see Identity.InterfaceMacs.
  #
  # Reuses primary_identity_interface?/1, so loopback, virtual, bridge, tunnel
  # and VRRP interfaces are excluded here exactly as they are for identity seeding.
  # InterfaceMacs additionally refuses locally-administered addresses and skips
  # values already registered, so a poll that discovers nothing new writes
  # nothing.
  #
  # Never fails ingestion: interface evidence is the point of this path, and
  # corroboration that could not be recorded is worth less than the interfaces
  # themselves.
  defp register_interface_macs(records, actor) do
    records
    |> Enum.filter(&primary_identity_interface?/1)
    |> Enum.group_by(& &1.device_id)
    |> Enum.each(fn {device_id, grouped} ->
      macs = Enum.map(grouped, & &1.if_phys_address)
      partition = grouped |> List.first() |> Map.get(:partition)

      InterfaceMacs.register(device_id, macs, partition, actor)
    end)

    :ok
  rescue
    error ->
      Logger.warning("Interface MAC registration failed: #{inspect(error)}")
      :ok
  end

  @spec ingest_topology(binary() | nil, map()) :: :ok | {:error, term()}
  def ingest_topology(message, _status) do
    actor = SystemActor.system(:mapper_topology_ingestor)

    with {:ok, updates} <- decode_payload(message),
         records = build_topology_records(updates),
         canonical_seed_records = sanitize_topology_records(records),
         resolved_records = resolve_topology_device_ids(canonical_seed_records),
         {:ok, promoted_records} <- promote_topology_sightings(resolved_records, actor) do
      final_records = resolve_topology_device_ids(promoted_records)

      if final_records == [] do
        Logger.debug("No topology links to ingest after device ID resolution")
        record_job_runs(updates, status: :success, source_kind: :topology)
        :ok
      else
        ingest_fenced_topology(final_records, updates, actor)
      end
    else
      {:error, reason} ->
        Logger.warning("Mapper topology ingestion failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp ingest_fenced_topology(records, updates, actor) do
    case write_fenced_topology(records, actor) do
      {:ok, written} ->
        dispatch_committed_topology_effects(written)

        record_job_runs(updates, status: :success, source_kind: :topology)

        :ok

      {:partial_error, written, {:exception, exception, stacktrace}} ->
        dispatch_committed_topology_effects(written)

        record_job_runs(updates,
          status: :error,
          source_kind: :topology,
          error: Exception.message(exception)
        )

        reraise exception, stacktrace

      {:partial_error, written, reason} ->
        dispatch_committed_topology_effects(written)
        record_job_runs(updates, status: :error, source_kind: :topology, error: reason)
        {:error, reason}

      {:error, reason} ->
        record_job_runs(updates, status: :error, source_kind: :topology, error: reason)
        {:error, reason}
    end
  end

  defp dispatch_committed_topology_effects(%{surviving: surviving, rejected: rejected}) do
    emit_topology_ingest_rejections(rejected)

    if surviving != [] do
      TopologyProjectionWorker.enqueue(:links, Enum.map(surviving, &public_topology_record/1))
    end
  end

  @doc false
  @spec topology_record_device_ids(map()) :: [String.t()]
  def topology_record_device_ids(record) when is_map(record) do
    [
      normalize_string(Map.get(record, :local_device_id)),
      normalize_string(Map.get(record, :neighbor_device_id))
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  @doc false
  @spec remap_topology_record(map(), %{String.t() => String.t()}) :: map()
  def remap_topology_record(record, remap) when is_map(remap) and map_size(remap) == 0, do: record

  def remap_topology_record(record, remap) when is_map(record) and is_map(remap) do
    local_id = Map.get(record, :local_device_id)
    neighbor_id = Map.get(record, :neighbor_device_id)

    record
    |> Map.put(:local_device_id, Map.get(remap, local_id, local_id))
    |> Map.put(:neighbor_device_id, Map.get(remap, neighbor_id, neighbor_id))
  end

  @doc false
  @spec combine_topology_attempt_results(map(), {:ok, map()} | {:error, term()}) ::
          {:ok, map()} | {:error, term()} | {:partial_error, map(), term()}
  def combine_topology_attempt_results(first, {:ok, second}) do
    {:ok,
     %{
       surviving: last_topology_records(first.surviving ++ second.surviving),
       rejected: first.rejected ++ second.rejected
     }}
  end

  def combine_topology_attempt_results(first, {:error, reason}) do
    if first.surviving == [] do
      {:error, reason}
    else
      {:partial_error, first, reason}
    end
  end

  defp empty_written_topology_result, do: %{surviving: [], rejected: []}

  defp write_fenced_topology(payload, actor) do
    records = payload ++ deterministic_wireguard_links(payload, nil)
    device_ids = Enum.flat_map(records, &topology_record_device_ids/1)
    {pins, merged} = Fence.pin_batch_with_merged_revisions(device_ids)

    batch = %{
      actor: actor,
      merged: merged,
      committed: nil,
      bootstrap?: topology_metric_bootstrap_enabled?(records)
    }

    tagged =
      Enum.with_index(records, fn record, index ->
        {topology_record_origins(record), Map.put(record, :mapper_order, index)}
      end)

    write_fenced_topology_tagged(tagged, batch, pins, %{}, MapSet.new())
  end

  defp direct_merge_target(uid, actor) do
    case MergeAudit.get_merged_to(uid, actor: actor) do
      {:ok, [%MergeAudit{to_device_id: target} | _]} -> target
      _ -> nil
    end
  end

  defp topology_record_origins(record) do
    {normalize_string(Map.get(record, :local_device_id)),
     normalize_string(Map.get(record, :neighbor_device_id))}
  end

  defp write_fenced_topology_tagged(tagged_records, batch, pins, redirect_sources, purged_ids) do
    run_test_hook(:mapper_topology_after_pin)

    {pins, retained} = Fence.take_retained(pins, :mapper_topology)
    {pins, newly_purged} = take_purged_pins(pins, purged_ids, :mapper_topology, batch.actor)
    withheld = MapSet.union(retained, newly_purged)

    live_tagged =
      Enum.reject(tagged_records, fn {_origins, record} ->
        topology_endpoint_in_set?(record, withheld)
      end)

    if live_tagged == [] or map_size(pins) == 0 do
      {:ok, empty_written_topology_result()}
    else
      run_fenced_topology_attempt(pins, live_tagged, batch, redirect_sources)
    end
  end

  defp run_fenced_topology_attempt(pins, live_tagged, batch, redirect_sources) do
    case fenced_topology_write_tagged(pins, live_tagged, batch, redirect_sources) do
      {:ok, {{written, invalid_redirects, retry}, stale_ids}} ->
        abandon_invalid_redirects(invalid_redirects, :mapper_topology)

        case retry do
          nil ->
            pins |> Map.take(MapSet.to_list(stale_ids)) |> Fence.abandon(:mapper_topology)
            {:ok, written}

          {records, retry_pins, redirects} ->
            retry_stale_topology(written, records, pins, batch, retry_pins, redirects)
        end

      {:error, _reason} = error ->
        error
    end
  end

  defp fenced_topology_write_tagged(pins, live_tagged, batch, redirect_sources) do
    run_in_redirect_transaction(redirect_sources, fn ->
      lock_redirect_union(pins, redirect_sources)

      Fence.fenced_write(pins, :mapper_topology, fn stale ->
        invalid_redirects = invalid_redirect_sources(redirect_sources, batch.actor)
        scrubbed = scrubbed_topology_ids(pins)

        {stale_records, fresh_records} =
          live_tagged
          |> Enum.reject(fn {{local_origin, neighbor_origin}, record} ->
            topology_endpoint_in_set?(record, scrubbed) or
              origin_invalid?(local_origin, invalid_redirects) or
              origin_invalid?(neighbor_origin, invalid_redirects)
          end)
          |> Enum.map(&elem(&1, 1))
          |> Enum.split_with(&topology_endpoint_in_set?(&1, stale))

        retry =
          if stale_records != [] and is_nil(batch.committed) do
            topology_retry_snapshot(stale_records, pins, stale, batch)
          end

        eligible = revalidate_topology_owners(fresh_records, batch.committed || %{})

        case execute_topology_bulk(eligible, pins, batch) do
          {:ok, written} -> {:ok, {written, invalid_redirects, retry}}
          {:error, reason} -> {:error, reason}
        end
      end)
    end)
  end

  defp topology_retry_snapshot(records, pins, stale, batch) do
    {observed, merged} = Fence.pin_batch_with_merged_revisions(MapSet.to_list(stale))

    redirects =
      for {uid, revision} <- merged,
          pin = Map.fetch!(pins, uid),
          (is_integer(pin) and revision == pin + 1) or batch.merged[uid] == revision,
          target = direct_merge_target(uid, batch.actor),
          is_binary(target) and target != uid,
          into: %{},
          do: {uid, {target, revision}}

    targets =
      redirects
      |> Enum.map(fn {_uid, {target, _revision}} -> target end)
      |> Enum.reject(&Map.has_key?(pins, &1))
      |> Fence.pin_batch()

    retry_pins =
      Map.merge(pins, observed, fn
        _uid, :merged, _current ->
          :merged

        _uid, previous, current
        when is_integer(previous) and is_integer(current) and current > previous + 1 ->
          previous

        _uid, _previous, current ->
          current
      end)

    {records, Map.merge(retry_pins, targets), redirects}
  end

  defp scrubbed_topology_ids(pins) do
    ids = Map.keys(pins)

    scrubbed =
      Device
      |> where([device], device.uid in ^ids and not is_nil(device.identity_purged_at))
      |> select([device], device.uid)
      |> Repo.all()

    Enum.each(scrubbed, &Fence.report_stale_target(:mapper_topology, &1, pins[&1]))
    MapSet.new(scrubbed)
  end

  defp revalidate_topology_owners(records, committed) do
    {inferred, ordinary} = Enum.split_with(records, &(&1[:resolved_fields] == :wireguard))

    ordinary = current_topology_records(ordinary)

    payload =
      committed
      |> Map.values()
      |> Enum.reject(&(&1[:resolved_fields] == :wireguard))
      |> Enum.concat(ordinary)
      |> Enum.sort_by(& &1.mapper_order)
      |> last_topology_records()

    enriched =
      enrich_resolved_topology_records(ordinary, %{
        devices_by_uid: topology_enrichment_devices(ordinary),
        strong_device_ids: strong_topology_device_ids(payload)
      })

    Enum.filter(enriched ++ revalidate_wireguard_links(inferred, payload), fn record ->
      previous = committed[normalized_topology_key(record)]
      is_nil(previous) or record.mapper_order > previous.mapper_order
    end)
  end

  defp current_topology_records(ordinary) do
    evidence =
      for record <- ordinary, {_, source} <- Map.get(record, :resolved_fields, %{}), do: source

    indexes = topology_indexes(for {original, _} <- evidence, original, do: original)
    owners = address_owners(for {_, ip} <- evidence, ip, do: ip)

    Enum.filter(ordinary, fn record ->
      index = indexes[normalize_partition(record.partition)]
      fields = Map.get(record, :resolved_fields, %{})
      Enum.all?(fields, &current_topology_owner?(&1, record, index, owners))
    end)
  end

  defp revalidate_wireguard_links([], _payload), do: []

  defp revalidate_wireguard_links(inferred, payload) do
    tunnels =
      payload
      |> deterministic_wireguard_links(hd(inferred))
      |> Map.new(&{wireguard_key(&1), &1})

    for record <- inferred,
        current = tunnels[wireguard_key(record)],
        do: Map.put(current, :mapper_order, record.mapper_order)
  end

  defp current_topology_owner?({field, {nil, ip}}, record, _index, owners) do
    address_owner(owners, topology_record_partition(record), ip, record[field]) == :current
  end

  defp current_topology_owner?({field, {original, ip}}, record, index, owners) do
    uid = record[field]

    (is_nil(ip) or address_owner(owners, topology_record_partition(record), ip, uid) != :displaced) and
      match?([%{^field => ^uid}], resolve_topology_endpoints([original], index))
  end

  defp wireguard_key(record) do
    Enum.sort([
      {record.local_device_id, record.local_if_name},
      {record.neighbor_device_id, record.neighbor_port_id}
    ])
  end

  defp address_owners([]), do: %{}
  defp address_owners([nil]), do: %{}

  defp address_owners(ips) do
    ips = ips |> Enum.map(&normalize_string/1) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    primary =
      Repo.all(
        from(d in Device,
          where: is_nil(d.deleted_at) and d.ip in ^ips,
          select: {d.partition, d.ip, d.uid, :current}
        )
      )

    aliases =
      Repo.all(
        from(a in DeviceAliasState,
          join: d in Device,
          on: d.uid == a.device_id,
          where: is_nil(d.deleted_at) and a.alias_type == :ip and a.alias_value in ^ips,
          select: {a.partition, a.alias_value, a.device_id, a.state}
        )
      )

    owners =
      Enum.reduce(aliases ++ primary, %{}, fn {partition, ip, uid, state}, acc ->
        key = {normalize_partition(partition), ip}
        status = if state in [:stale, :replaced, :archived], do: :displaced, else: :current
        Map.update(acc, key, %{uid => status}, &Map.put(&1, uid, status))
      end)

    []
    |> topology_identifiers(ips)
    |> Repo.all()
    |> Enum.reduce(owners, fn {_type, ip, device_id, partition}, acc ->
      uid = normalize_string(device_id)

      if canonical_topology_uid?(uid) do
        Map.put(acc, {normalize_partition(partition), ip}, %{uid => :current})
      else
        acc
      end
    end)
  end

  defp address_owner(_owners, _partition, _ip, nil), do: :unknown

  defp address_owner(owners, partition, ip, uid) do
    holders = Map.get(owners, {normalize_partition(partition), normalize_string(ip)}, %{})

    case Map.fetch(holders, uid) do
      {:ok, status} -> status
      :error -> if :current in Map.values(holders), do: :displaced, else: :unknown
    end
  end

  defp execute_topology_bulk([], _pins, _batch), do: {:ok, empty_written_topology_result()}

  defp execute_topology_bulk(fresh_records, pins, %{actor: actor, bootstrap?: bootstrap?}) do
    # Bootstrap settings only for accepted links in this transaction.
    # Projection and rejection telemetry run after commit.
    fresh_records = last_topology_records(fresh_records)
    rows = Enum.map(fresh_records, &public_topology_record/1)

    case insert_bulk(rows, TopologyLink, actor, "topology") do
      {:ok, %{rejected: rejected}} ->
        surviving = reject_rejected_topology_records(fresh_records, rejected)

        if bootstrap? do
          surviving
          |> Enum.filter(fn record ->
            is_integer(Map.get(pins, normalize_string(Map.get(record, :local_device_id))))
          end)
          |> bootstrap_topology_interface_metrics(actor)
        end

        {:ok, %{surviving: surviving, rejected: rejected}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc false
  @spec live_topology_retry_ids([map()], %{String.t() => Fence.batch_pin()}, %{
          String.t() => String.t()
        }) :: MapSet.t()
  def live_topology_retry_ids(stale_records, pins, remap) do
    stale_records
    |> Enum.flat_map(&topology_record_device_ids/1)
    |> Enum.filter(fn uid ->
      pin = Map.get(pins, uid)
      is_integer(pin) or pin == :merged or Map.get(remap, uid, uid) != uid
    end)
    |> MapSet.new(&Map.get(remap, &1, &1))
  end

  defp retry_stale_topology(written, records, pins, batch, retry_pins, redirects) do
    remap = Map.new(redirects, fn {uid, {target, _revision}} -> {uid, target} end)
    live_ids = live_topology_retry_ids(records, pins, remap)
    committed = Map.new(written.surviving, &{normalized_topology_key(&1), &1})

    tagged =
      Enum.map(records, fn record ->
        {topology_record_origins(record), remap_topology_record(record, remap)}
      end)

    ids = Enum.flat_map(tagged, fn {_, record} -> topology_record_device_ids(record) end)
    run_test_hook(:mapper_topology_before_retry_pin)

    targets = Map.take(retry_pins, ids)

    retry_batch = %{batch | committed: committed}

    second_result =
      write_fenced_topology_tagged(tagged, retry_batch, targets, redirects, live_ids)

    combine_topology_attempt_results(written, second_result)
  rescue
    exception ->
      if written.surviving == [] do
        reraise exception, __STACKTRACE__
      else
        {:partial_error, written, {:exception, exception, __STACKTRACE__}}
      end
  end

  defp topology_endpoint_in_set?(record, id_set) do
    if MapSet.size(id_set) == 0 do
      false
    else
      record
      |> topology_record_device_ids()
      |> Enum.any?(&MapSet.member?(id_set, &1))
    end
  end

  defp origin_invalid?(nil, _invalid_redirects), do: false

  defp origin_invalid?(origin_id, invalid_redirects),
    do: MapSet.member?(invalid_redirects, origin_id)

  @required_topology_metrics ~w(ifInOctets ifInUcastPkts ifOutOctets ifOutUcastPkts)
  @required_topology_metrics_hc ~w(ifHCInOctets ifHCInUcastPkts ifHCOutOctets ifHCOutUcastPkts)
  @truthy_string_values MapSet.new(~w(true 1 yes on))
  @falsey_string_values MapSet.new(~w(false 0 no off))
  @topology_evidence_classes [
    "direct-physical",
    "direct-logical",
    "hosted-virtual",
    "inferred-segment",
    "observed-only"
  ]
  @topology_relation_families [
    "CONNECTS_TO",
    "LOGICAL_PEER",
    "HOSTED_ON",
    "ATTACHED_TO",
    "INFERRED_TO",
    "OBSERVED_TO"
  ]

  @doc false
  def topology_metric_bootstrap_targets(records) when is_list(records) do
    records
    |> Enum.reduce(MapSet.new(), fn record, acc ->
      device_id =
        normalize_string(Map.get(record, :local_device_id) || Map.get(record, "local_device_id"))

      if_index = Map.get(record, :local_if_index) || Map.get(record, "local_if_index")

      if is_binary(device_id) and is_integer(if_index) and if_index > 0 do
        MapSet.put(acc, {device_id, if_index})
      else
        acc
      end
    end)
    |> MapSet.to_list()
  end

  def topology_metric_bootstrap_targets(_), do: []

  @doc false
  def topology_metric_bootstrap_enabled?(records, default_enabled \\ nil)

  def topology_metric_bootstrap_enabled?(records, default_enabled) when is_list(records) do
    default =
      if is_boolean(default_enabled) do
        default_enabled
      else
        Application.get_env(
          :serviceradar_core,
          :topology_interface_metrics_autobootstrap_enabled,
          true
        ) == true
      end

    override =
      Enum.reduce_while(records, nil, fn record, _acc ->
        metadata = Map.get(record, :metadata) || Map.get(record, "metadata")

        value =
          parse_optional_bool(
            metadata_value(metadata, "topology_snmp_bootstrap_enabled") ||
              metadata_value(metadata, "topology_interface_metrics_autobootstrap_enabled")
          )

        if is_nil(value), do: {:cont, nil}, else: {:halt, value}
      end)

    case override do
      nil -> default
      value -> value
    end
  end

  def topology_metric_bootstrap_enabled?(_, default_enabled) when is_boolean(default_enabled),
    do: default_enabled

  def topology_metric_bootstrap_enabled?(_, _), do: true

  defp parse_optional_bool(nil), do: nil

  defp parse_optional_bool(v) when is_binary(v) do
    normalized = v |> String.trim() |> String.downcase()

    cond do
      MapSet.member?(@truthy_string_values, normalized) -> true
      MapSet.member?(@falsey_string_values, normalized) -> false
      true -> nil
    end
  end

  @doc false
  def merge_required_topology_metrics(existing, interface_or_available_metrics \\ nil)

  def merge_required_topology_metrics(existing, interface_or_available_metrics)
      when is_list(existing) do
    required =
      @required_topology_metrics ++
        hc_required_topology_metrics(interface_or_available_metrics)

    (existing ++ required)
    |> Enum.map(&to_string/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  def merge_required_topology_metrics(_, interface_or_available_metrics) do
    @required_topology_metrics ++ hc_required_topology_metrics(interface_or_available_metrics)
  end

  defp hc_required_topology_metrics(nil), do: []

  defp hc_required_topology_metrics(%{available_metrics: available_metrics}) do
    hc_required_topology_metrics(available_metrics)
  end

  defp hc_required_topology_metrics(available_metrics) when is_list(available_metrics) do
    names =
      available_metrics
      |> Enum.filter(&is_map/1)
      |> Enum.map(fn metric ->
        Map.get(metric, "name") || Map.get(metric, :name) || ""
      end)
      |> MapSet.new(&to_string/1)

    if MapSet.member?(names, "ifHCInOctets") or MapSet.member?(names, "ifHCOutOctets") do
      @required_topology_metrics_hc
    else
      []
    end
  end

  defp hc_required_topology_metrics(_), do: []

  defp bootstrap_topology_interface_metrics(records, actor) do
    records
    |> topology_metric_bootstrap_targets()
    |> Enum.each(fn {device_id, if_index} ->
      ensure_topology_interface_metric_settings(device_id, if_index, actor)
    end)

    :ok
  rescue
    e ->
      Logger.warning("Topology interface metric bootstrap failed: #{inspect(e)}")
      :ok
  end

  defp ensure_topology_interface_metric_settings(device_id, if_index, actor) do
    with {:ok, interface} <- latest_interface_for_ifindex(device_id, if_index, actor),
         true <- is_binary(interface.interface_uid) and interface.interface_uid != "" do
      existing =
        case InterfaceSettings.get_by_interface(device_id, interface.interface_uid, actor: actor) do
          {:ok, settings} -> settings
          _ -> nil
        end

      case topology_interface_settings_patch(existing, interface) do
        nil ->
          {:ok, existing}

        patch ->
          InterfaceSettings.upsert(
            device_id,
            interface.interface_uid,
            patch,
            actor: actor
          )
      end
    else
      _ -> :ok
    end
  rescue
    e ->
      Logger.debug(
        "Topology interface metric bootstrap skipped for #{device_id}/ifindex:#{if_index}: #{inspect(e)}"
      )

      :ok
  end

  defp latest_interface_for_ifindex(device_id, if_index, actor)
       when is_binary(device_id) and is_integer(if_index) do
    query =
      Interface
      |> Ash.Query.filter(device_id == ^device_id and if_index == ^if_index)
      |> Ash.Query.sort(timestamp: :desc)
      |> Ash.Query.limit(1)

    case Ash.read_one(query, actor: actor) do
      {:ok, nil} -> {:error, :not_found}
      {:ok, interface} -> {:ok, interface}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc false
  def topology_interface_settings_patch(existing, interface_or_available_metrics \\ nil)

  def topology_interface_settings_patch(existing, interface_or_available_metrics) do
    existing_selected =
      case existing do
        nil -> []
        settings -> Map.get(settings, :metrics_selected) || []
      end

    enabled? =
      case existing do
        nil -> false
        settings -> Map.get(settings, :metrics_enabled) == true
      end

    selected =
      merge_required_topology_metrics(existing_selected, interface_or_available_metrics)

    if enabled? and selected == existing_selected do
      nil
    else
      %{metrics_enabled: true, metrics_selected: selected}
    end
  end

  defp promote_topology_sightings([], _actor), do: {:ok, []}

  defp promote_topology_sightings(records, actor) do
    if identity_auto_promotion_allowed?() do
      do_promote_topology_sightings(records, actor)
    else
      {:ok, records}
    end
  end

  defp do_promote_topology_sightings(records, actor) do
    endpoint_promotion? = endpoint_identity_promotion_enabled?()

    %{endpoint: endpoint_candidates, ip: candidates, suppressed: suppressed_count} =
      partition_topology_sighting_candidates(records, endpoint_promotion?)

    cond do
      endpoint_promotion? and
          (candidates != [] or endpoint_candidates != [] or suppressed_count > 0) ->
        Logger.info(
          "topology_sighting_promotion_stats total=#{length(records)} candidates=#{length(candidates)} endpoint_candidates=#{length(endpoint_candidates)} suppressed=#{suppressed_count}"
        )

      candidates != [] or suppressed_count > 0 ->
        Logger.info(
          "topology_sighting_promotion_stats total=#{length(records)} candidates=#{length(candidates)} suppressed=#{suppressed_count}"
        )

      true ->
        :ok
    end

    Enum.each(endpoint_candidates, &promote_endpoint_topology_sighting(&1, actor))

    promoted_ip_to_uid =
      Enum.reduce(candidates, %{}, fn candidate, acc ->
        case promote_topology_sighting(candidate, actor) do
          {:ok, ip, uid} when is_binary(ip) and is_binary(uid) ->
            Map.put_new(acc, {normalize_partition(candidate.partition), ip}, uid)

          _ ->
            acc
        end
      end)

    updated_records =
      if map_size(promoted_ip_to_uid) == 0 do
        records
      else
        Enum.map(records, fn record ->
          if ambiguous_neighbor?(record) or
               canonical_topology_uid?(normalize_string(record.neighbor_device_id)) do
            record
          else
            ip = normalize_alias_ip(record.neighbor_mgmt_addr)

            case Map.get(promoted_ip_to_uid, {normalize_partition(record.partition), ip}) do
              uid when is_binary(uid) ->
                record
                |> Map.put(:neighbor_device_id, uid)
                |> mark_resolved_field(:neighbor_device_id, {nil, ip})

              _ ->
                record
            end
          end
        end)
      end

    {:ok, updated_records}
  rescue
    e ->
      Logger.warning("Topology sighting promotion failed: #{inspect(e)}")
      {:ok, records}
  end

  # Endpoint attachment identity promotion (task: fix-topology-evidence-pipeline-
  # resilience 3.1). When disabled (default), the legacy candidate/suppression
  # split is unchanged: FDB neighbors matching the 4-way suppression conjunction
  # never mint devices. When enabled, MAC-carrying FDB/UniFi-client neighbors are
  # carved out FIRST and promoted with MAC+partition-keyed provisional `sr:`
  # identities instead of being suppressed; the remaining records keep the legacy
  # IP-keyed candidate rules (including suppression for MAC-less records —
  # identity is never keyed on IP alone here, per the network-agnostic rule).
  @doc false
  def partition_topology_sighting_candidates(records, endpoint_promotion_enabled?)
      when is_list(records) do
    # Neither promotion path can disambiguate clients using a shared MAC or
    # neighbors whose name matches several devices.
    records = Enum.reject(records, &ambiguous_neighbor?/1)

    {endpoint_candidates, remaining} =
      if endpoint_promotion_enabled? do
        Enum.split_with(records, &endpoint_identity_candidate?/1)
      else
        {[], records}
      end

    candidates = Enum.filter(remaining, &topology_sighting_candidate?/1)

    suppressed_count =
      Enum.count(remaining, fn record ->
        topology_sighting_candidate_base?(record) and
          suppress_topology_sighting_candidate?(record)
      end)

    %{endpoint: endpoint_candidates, ip: candidates, suppressed: suppressed_count}
  end

  defp identity_auto_promotion_allowed? do
    not RuntimeFeatureSettingsRuntime.enabled?(:sightings_only_mode) and
      RuntimeFeatureSettingsRuntime.enabled?(:identity_promotion_enabled)
  end

  defp endpoint_identity_promotion_enabled? do
    RuntimeFeatureSettingsRuntime.enabled?(:topology_endpoint_identity_promotion_enabled)
  end

  defp topology_sighting_candidate?(record) when is_map(record) do
    topology_sighting_candidate_base?(record) and
      not suppress_topology_sighting_candidate?(record)
  end

  defp topology_sighting_candidate?(_), do: false

  defp topology_sighting_candidate_base?(record) when is_map(record) do
    not present?(record.neighbor_device_id) and
      valid_alias_ip?(normalize_alias_ip(record.neighbor_mgmt_addr)) and
      present?(record.local_device_id)
  end

  defp topology_sighting_candidate_base?(_), do: false

  @doc false
  def suppress_topology_sighting_candidate?(record) when is_map(record) do
    protocol = normalize_topology_protocol(record.protocol)
    confidence_reason = metadata_value(record.metadata, "confidence_reason")
    source = metadata_value(record.metadata, "source")
    neighbor_name_present? = present?(normalize_string(record.neighbor_system_name))

    protocol == "snmp-l2" and
      confidence_reason == "single_identifier_inference" and
      source == "snmp-arp-fdb" and
      not neighbor_name_present?
  end

  def suppress_topology_sighting_candidate?(_record), do: false

  # Evidence sources whose neighbors are ordinary hosts observed behind a switch
  # port / AP association (ARP+FDB correlation, UniFi client tables, and
  # direct-physical LLDP/CDP endpoint sightings). Promotion only ever fires for
  # UNRESOLVED neighbors, so resolved infrastructure never reaches it; residual
  # un-inventoried infrastructure is filtered downstream by the device-side
  # guards (`endpoint_attachment_candidate_device?/1`).
  @endpoint_attachment_sighting_sources ~w(snmp-arp-fdb unifi-api-port-table unifi-api-wireless-client unifi-api-wired-client lldp cdp)

  @doc false
  def endpoint_identity_candidate?(record) when is_map(record) do
    not present?(record.neighbor_device_id) and
      present?(record.local_device_id) and
      metadata_value(record.metadata, "source") in @endpoint_attachment_sighting_sources and
      normalize_mac(record.neighbor_chassis_id) != nil
  end

  def endpoint_identity_candidate?(_record), do: false

  # Weak L2 pairings (cross-subnet ARP+FDB, observed joins across devices) may
  # put one host's chassis MAC next to another host's IP. That is topology
  # evidence, not identity: never register the MAC onto the IP's device.
  @weak_l2_identity_reasons ~w(cross_subnet_arp_fdb_port_mapping cross_device_arp_fdb_join)

  @doc false
  def endpoint_ip_mac_bind_allowed?(metadata) when is_map(metadata) do
    not weak_l2_neighbor_identity?(metadata)
  end

  def endpoint_ip_mac_bind_allowed?(_), do: true

  @doc false
  def weak_l2_neighbor_identity?(metadata) when is_map(metadata) do
    reason =
      metadata_value(metadata, "topology_last_seen_confidence_reason") ||
        metadata_value(metadata, "confidence_reason")

    reason in @weak_l2_identity_reasons
  end

  def weak_l2_neighbor_identity?(_), do: false

  @doc false
  def endpoint_identity_confidence_tier(evidence_class) do
    case normalize_topology_evidence_class(evidence_class) do
      "endpoint-attachment" -> "high"
      "direct-physical" -> "high"
      "direct-logical" -> "high"
      "hosted-virtual" -> "medium"
      "inferred-segment" -> "medium"
      "observed-only" -> "low"
      _ -> "low"
    end
  end

  # LLDP/CDP-promoted endpoint identities are deliberately capped at "medium":
  # the physical adjacency is direct, but a chassis MAC alone says less about
  # the endpoint's identity than a controller/FDB-correlated sighting, so they
  # must not inherit the direct-physical -> "high" identity tier.
  @doc false
  def endpoint_identity_confidence_tier(evidence_class, source) when source in ["lldp", "cdp"] do
    case endpoint_identity_confidence_tier(evidence_class) do
      "high" -> "medium"
      tier -> tier
    end
  end

  def endpoint_identity_confidence_tier(evidence_class, _source),
    do: endpoint_identity_confidence_tier(evidence_class)

  defp promote_endpoint_topology_sighting(record, actor) do
    mac = normalize_mac(record.neighbor_chassis_id)
    partition = normalize_partition(record.partition)
    candidate_ip = endpoint_candidate_ip(record)
    metadata = endpoint_topology_candidate_metadata(record, mac)

    case resolve_or_create_endpoint_topology_device(
           mac,
           candidate_ip,
           partition,
           record,
           metadata,
           actor
         ) do
      {:ok, uid} ->
        _ = touch_topology_candidate(uid, candidate_ip, metadata, actor, {:mac, partition})

      {:bound, uid} ->
        _ = touch_topology_candidate(uid, candidate_ip, metadata, actor, {:ip, partition})

      {:error, reason} ->
        Logger.debug(
          "Endpoint topology sighting promotion skipped for mac #{mac}: #{inspect(reason)}"
        )
    end
  end

  defp endpoint_candidate_ip(record) do
    ip = normalize_alias_ip(record.neighbor_mgmt_addr)
    if valid_alias_ip?(ip), do: ip
  end

  # Identity is keyed on the neighbor MAC within the partition: DIRE resolution
  # consults registered MAC identifiers and the merge-audit canonical mapping
  # first, then falls back to the deterministic MAC+partition-seeded `sr:` uid
  # (never the IP when a MAC is present), so repeated sightings of the same
  # hardware converge on one uid and distinct MACs mint distinct devices.
  defp resolve_or_create_endpoint_topology_device(
         mac,
         candidate_ip,
         partition,
         record,
         metadata,
         actor
       ) do
    source_device_id = record.local_device_id

    with {:ok, uid} <- resolve_device_uid_via_dire(candidate_ip, partition, [mac], actor) do
      entry =
        sighting_entry(
          uid,
          candidate_ip,
          partition,
          [mac],
          sighting_metadata(metadata, source_device_id),
          [record],
          fn _records -> reported_neighbor_macs(record) end
        )

      # DIRE resolved the sighting onto a known identity (MAC identifier, alias,
      # or merge-audit canonical hit) — reuse it through its lifecycle, never duplicate.
      case retained_mapper_uid(entry, %{}, %{}, actor) do
        :new ->
          bind_or_create_endpoint_topology_device(
            uid,
            mac,
            candidate_ip,
            partition,
            source_device_id,
            metadata,
            actor
          )

        resolved ->
          resolved
      end
    end
  end

  defp bind_or_create_endpoint_topology_device(
         uid,
         mac,
         candidate_ip,
         partition,
         source_device_id,
         metadata,
         actor
       ) do
    existing_uid = find_live_device_uid_by_ip(candidate_ip, partition, actor)

    if is_binary(existing_uid) and bindable_endpoint_ip_device?(existing_uid, mac, actor) and
         endpoint_ip_mac_bind_allowed?(metadata) do
      # The sighting's IP already belongs to a live device with no
      # conflicting MAC identity (e.g. an IP-only hypervisor record). DIRE
      # never consults the IP when a strong MAC is present, so bind here
      # and register the MAC so future sightings resolve via DIRE instead
      # of minting a provisional duplicate. Distinct MAC = different
      # hardware: when the device already carries a different MAC (column
      # or registered identifier), shared-IP evidence (DHCP churn, NAT/VIP
      # reuse) must never merge them, so the guard falls through to the
      # deterministic MAC-seeded mint below.
      #
      # Cross-subnet / observed-join FDB is excluded: that evidence can
      # pair one chassis MAC with another host's IP, which is how a dead
      # MikroTik CHR absorbed a live vJunos identity.
      case register_fenced_mapper_mac_identifiers(
             existing_uid,
             [mac],
             candidate_ip,
             partition,
             actor
           ) do
        {:error, :mac_conflict} ->
          create_endpoint_topology_device(
            uid,
            mac,
            candidate_ip,
            partition,
            source_device_id,
            metadata,
            actor
          )

        other ->
          other
      end
    else
      create_endpoint_topology_device(
        uid,
        mac,
        candidate_ip,
        partition,
        source_device_id,
        metadata,
        actor
      )
    end
  end

  defp find_live_device_uid_by_ip(nil, _partition, _actor), do: nil

  defp find_live_device_uid_by_ip(candidate_ip, partition, actor) do
    case lookup_address_uids([candidate_ip], partition) do
      %{^candidate_ip => uid} when is_binary(uid) ->
        uid

      _ ->
        case find_device_uid_by_alias(candidate_ip, partition, actor) do
          {:ok, uid} when is_binary(uid) and uid != "" -> uid
          _ -> nil
        end
    end
  end

  # Identity-safety guard for the IP/alias bind: only a device with NO MAC
  # identity at all — empty `mac` column and no registered :mac identifier
  # rows — or one matching the sighting MAC may be bound. A failed check
  # counts as a conflict (do not bind) rather than crashing the promotion.
  # Alias reactivation can commit during address lookup even if this
  # separate MAC binding check rejects the candidate.
  defp bindable_endpoint_ip_device?(device_uid, mac, actor) do
    not device_mac_column_conflict?(device_uid, mac, actor) and
      not registered_mac_identifier_conflict?(device_uid, mac)
  end

  defp device_mac_column_conflict?(device_uid, mac, actor) do
    case Device.get_by_uid(device_uid, false, actor: actor) do
      {:ok, %Device{deleted_at: nil} = device} ->
        device_mac = normalize_mac(device.mac)
        is_binary(device_mac) and device_mac != mac

      _ ->
        # Unloadable device: treat as conflicting rather than binding blind.
        true
    end
  rescue
    e ->
      Logger.warning("Endpoint bind MAC column check raised for #{device_uid}: #{inspect(e)}")
      true
  end

  defp registered_mac_identifier_conflict?(device_uid, mac) do
    registered =
      from(di in DeviceIdentifier,
        where: di.device_id == ^device_uid,
        where: di.identifier_type == ^"mac",
        select: di.identifier_value
      )
      |> Repo.all()
      |> Enum.map(&normalize_mac/1)
      |> Enum.reject(&is_nil/1)

    registered != [] and mac not in registered
  rescue
    e ->
      Logger.warning("Endpoint bind MAC identifier check raised for #{device_uid}: #{inspect(e)}")

      true
  end

  defp bindable_macs?(device_uid, macs, actor) do
    Enum.all?(macs, &bindable_endpoint_ip_device?(device_uid, &1, actor))
  end

  defp register_fenced_mapper_mac_identifiers(uid, macs, ip, partition, actor) do
    pins = Fence.pin_batch([uid])
    {pins, retained} = Fence.take_retained(pins, :mapper_topology_candidate)
    {pins, absent} = take_absent_pins(pins, :mapper_topology_candidate)

    cond do
      MapSet.member?(retained, uid) ->
        {:error, :retained_tombstone}

      MapSet.member?(absent, uid) ->
        {:error, :absent_device}

      true ->
        execute_fenced_mac_registration(uid, pins, macs, ip, partition, actor)
    end
  end

  defp execute_fenced_mac_registration(uid, pins, macs, ip, partition, actor) do
    case Fence.fenced_write(pins, :mapper_topology_candidate, fn stale ->
           cond do
             MapSet.member?(stale, uid) ->
               {:ok, :stale}

             address_owner(address_owners([ip]), partition, ip, uid) != :current ->
               {:ok, :stale}

             not bindable_macs?(uid, macs, actor) ->
               {:ok, :conflict}

             true ->
               case register_mapper_mac_identifiers(uid, macs, ip, partition, actor, :defer) do
                 :ok -> {:ok, :written}
                 {:error, _} = error -> error
               end
           end
         end) do
      {:ok, {:written, _stale}} ->
        {:bound, uid}

      {:ok, {:conflict, _stale}} ->
        {:error, :mac_conflict}

      {:ok, {:stale, _stale}} ->
        Fence.abandon(pins, :mapper_topology_candidate)
        {:error, :identity_fence_stale}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp create_endpoint_topology_device(
         uid,
         mac,
         candidate_ip,
         partition,
         source_device_id,
         metadata,
         actor
       ) do
    attrs =
      maybe_put(
        %{
          uid: uid,
          partition: partition,
          mac: mac,
          discovery_sources: ["mapper", "sighting"],
          metadata: sighting_metadata(metadata, source_device_id)
        },
        :ip,
        candidate_ip
      )

    pins = Fence.pin_batch([uid])
    {pins, retained} = Fence.take_retained(pins, :mapper_topology_candidate)

    if MapSet.member?(retained, uid) do
      {:error, :retained_tombstone}
    else
      execute_create_endpoint_device(pins, uid, mac, candidate_ip, partition, attrs, actor)
    end
  end

  defp execute_create_endpoint_device(pins, uid, mac, candidate_ip, partition, attrs, actor) do
    case Fence.fenced_write(pins, :mapper_topology_candidate, fn stale ->
           if MapSet.member?(stale, uid) do
             {:error, :identity_fence_stale}
           else
             create_endpoint_device_and_mac(uid, mac, candidate_ip, partition, attrs, actor)
           end
         end) do
      {:ok, {^uid, _stale}} ->
        {:ok, uid}

      {:error, %Invalid{errors: errors}} ->
        recover_existing_device_uid(uid, candidate_ip, partition, errors, actor)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp create_endpoint_device_and_mac(uid, mac, candidate_ip, partition, attrs, actor) do
    changeset = Ash.Changeset.for_create(Device, :create, attrs)

    with {:ok, _device} <- Ash.create(changeset, actor: actor),
         :ok <-
           register_mapper_mac_identifiers(uid, [mac], candidate_ip, partition, actor, :defer) do
      {:ok, uid}
    end
  end

  @doc false
  def endpoint_topology_candidate_metadata(record, mac) when is_map(record) do
    evidence_class = metadata_value(record.metadata, "evidence_class")
    source = metadata_value(record.metadata, "source")

    record
    |> topology_candidate_metadata()
    |> Map.put("topology_last_seen_neighbor_mac", mac)
    |> Map.put(
      "identity_confidence_tier",
      endpoint_identity_confidence_tier(evidence_class, source)
    )
  end

  defp promote_topology_sighting(record, actor) do
    candidate_ip = normalize_alias_ip(record.neighbor_mgmt_addr)
    partition = normalize_partition(record.partition)
    metadata = topology_candidate_metadata(record)

    case resolve_or_create_topology_candidate_uid(
           candidate_ip,
           partition,
           record,
           metadata,
           actor
         ) do
      {:ok, uid} ->
        case touch_topology_candidate(uid, candidate_ip, metadata, actor, {:ip, partition}) do
          {:ok, touched_uid} -> {:ok, candidate_ip, touched_uid}
          {:error, _reason} -> :skip
        end

      {:error, reason} ->
        Logger.debug(
          "Topology sighting candidate promotion skipped for #{candidate_ip}: #{inspect(reason)}"
        )

        :skip
    end
  end

  defp resolve_or_create_topology_candidate_uid(candidate_ip, partition, record, metadata, actor) do
    case lookup_address_uids([candidate_ip], partition) do
      %{^candidate_ip => uid} ->
        {:ok, uid}

      _ ->
        case find_device_uid_by_alias(candidate_ip, partition, actor) do
          {:ok, uid} when is_binary(uid) and uid != "" ->
            {:ok, uid}

          _ ->
            create_topology_candidate_device_for_ip(
              candidate_ip,
              partition,
              record,
              metadata,
              actor
            )
        end
    end
  end

  defp create_topology_candidate_device_for_ip(candidate_ip, partition, record, metadata, actor) do
    with {:ok, uid} <- resolve_device_uid_via_dire(candidate_ip, partition, [], actor) do
      metadata = sighting_metadata(metadata, record.local_device_id)

      # DIRE resolved the sighting onto a known identity (identifier, alias, or
      # merge-audit canonical hit) — reuse it through its lifecycle, never duplicate.
      with :new <-
             retained_mapper_uid(
               sighting_entry(uid, candidate_ip, partition, [], metadata, [record], fn _records ->
                 reported_neighbor_macs(record)
               end),
               %{},
               %{},
               actor
             ) do
        attrs = %{
          uid: uid,
          ip: candidate_ip,
          partition: partition,
          discovery_sources: ["mapper", "sighting"],
          metadata: metadata
        }

        create_fenced_provisional_device(
          uid,
          candidate_ip,
          attrs,
          :mapper_topology_candidate,
          actor
        )
      end
    end
  end

  @doc false
  def touch_topology_candidate(uid, candidate_ip, metadata, actor) do
    touch_topology_candidate(uid, candidate_ip, metadata, actor, {:ip, nil})
  end

  defp touch_topology_candidate(uid, candidate_ip, metadata, actor, evidence) do
    pins = Fence.pin_batch([uid])
    {pins, retained} = Fence.take_retained(pins, :mapper_topology_candidate)
    {pins, absent} = take_absent_pins(pins, :mapper_topology_candidate)

    cond do
      MapSet.member?(retained, uid) ->
        {:error, :retained_tombstone}

      MapSet.member?(absent, uid) ->
        {:error, :absent_device}

      true ->
        execute_touch_topology_candidate(pins, uid, candidate_ip, metadata, actor, evidence)
    end
  rescue
    e ->
      Logger.debug("Failed to refresh topology candidate #{uid}: #{inspect(e)}")
      {:error, e}
  end

  defp execute_touch_topology_candidate(pins, uid, candidate_ip, metadata, actor, evidence) do
    case Fence.fenced_write(pins, :mapper_topology_candidate, fn stale ->
           if MapSet.member?(stale, uid) do
             {:ok, :stale}
           else
             update_live_topology_candidate(uid, candidate_ip, metadata, actor, evidence)
           end
         end) do
      {:ok, {{:updated, ^uid}, _stale}} ->
        {:ok, uid}

      {:ok, {{:skipped, _}, _stale}} ->
        {:error, :not_live}

      {:ok, {:stale, _stale}} ->
        Fence.abandon(pins, :mapper_topology_candidate)
        {:error, :identity_fence_stale}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp update_live_topology_candidate(uid, candidate_ip, metadata, actor, {source, partition}) do
    with {:ok, %Device{deleted_at: nil} = device} <- Device.get_by_uid(uid, false, actor: actor),
         owners = address_owners([candidate_ip]),
         owner = address_owner(owners, partition || device.partition, candidate_ip, uid),
         true <- source == :mac or owner != :displaced do
      merged_metadata = Map.merge(Map.new(device.metadata || %{}), metadata)
      merged_sources = merge_topology_discovery_sources(device.discovery_sources)
      attrs = %{metadata: merged_metadata, discovery_sources: merged_sources}

      attrs =
        if present?(device.ip) or is_nil(candidate_ip) or owner == :displaced,
          do: attrs,
          else: Map.put(attrs, :ip, candidate_ip)

      case device
           |> Ash.Changeset.for_update(:update, attrs)
           |> Ash.update(actor: actor) do
        {:ok, _updated} -> {:ok, {:updated, uid}}
        {:error, reason} -> {:error, reason}
      end
    else
      false -> {:ok, :stale}
      _ -> {:ok, {:skipped, uid}}
    end
  end

  defp create_fenced_provisional_device(uid, ip, attrs, pipeline, actor) do
    pins = Fence.pin_batch([uid])
    {pins, retained} = Fence.take_retained(pins, pipeline)

    if MapSet.member?(retained, uid) do
      {:error, :retained_tombstone}
    else
      case Fence.fenced_write(pins, pipeline, fn stale ->
             if MapSet.member?(stale, uid) do
               {:error, :identity_fence_stale}
             else
               Device
               |> Ash.Changeset.for_create(:create, attrs)
               |> Ash.create(actor: actor)
             end
           end) do
        {:ok, {_device, _stale}} ->
          {:ok, uid}

        {:error, %Invalid{errors: errors}} ->
          recover_existing_device_uid(uid, ip, attrs.partition, errors, actor)

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp merge_topology_discovery_sources(existing_sources) do
    (List.wrap(existing_sources) ++ ["mapper", "sighting"])
    |> Enum.map(&to_string/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  @doc false
  def topology_candidate_metadata(record) when is_map(record) do
    case_result =
      case record.timestamp do
        %DateTime{} = dt -> dt
        _ -> DateTime.utc_now()
      end

    ts =
      case_result
      |> DateTime.truncate(:second)
      |> DateTime.to_iso8601()

    confidence_tier = metadata_value(record.metadata, "confidence_tier") || "low"
    confidence_score = metadata_value(record.metadata, "confidence_score")
    confidence_reason = metadata_value(record.metadata, "confidence_reason")

    %{
      "topology_last_seen_at" => ts,
      "topology_last_seen_neighbor_ip" => normalize_alias_ip(record.neighbor_mgmt_addr),
      "topology_last_seen_from_device_id" => normalize_string(record.local_device_id),
      "topology_last_seen_protocol" => normalize_topology_protocol(record.protocol),
      "topology_last_seen_confidence_tier" => confidence_tier,
      "topology_last_seen_confidence_score" => to_string(confidence_score || ""),
      "topology_last_seen_confidence_reason" => to_string(confidence_reason || "")
    }
  end

  def record_runs_from_payload(message) do
    case decode_payload(message) do
      {:ok, updates} ->
        record_job_runs(updates, status: :success, source_kind: :devices)

      {:error, reason} ->
        Logger.debug("Mapper job run decode failed: #{inspect(reason)}")
        :ok
    end
  end

  defp decode_payload(nil), do: {:ok, []}

  defp decode_payload(message) when is_binary(message) do
    case Jason.decode(message) do
      {:ok, updates} when is_list(updates) -> {:ok, updates}
      {:ok, _} -> {:error, :unexpected_payload}
      {:error, reason} -> {:error, reason}
    end
  end

  defp decode_payload(_message), do: {:error, :unsupported_payload}

  defp build_interface_records(updates) do
    updates
    |> Enum.reduce([], fn update, acc ->
      case normalize_interface(update) do
        nil -> acc
        record -> [record | acc]
      end
    end)
    |> Enum.reverse()
  end

  # normalize_interface/1 only knows the subnets the incoming interface reports.
  # Once each record names its device, the subnets already persisted for that
  # device decide too.
  defp drop_persisted_broadcast_ips(records) do
    persisted_cidrs =
      records
      |> Enum.map(& &1.device_id)
      |> AliasPolicy.known_cidrs_by_device_ids()

    Enum.map(records, fn record ->
      case Map.get(persisted_cidrs, record.device_id, []) do
        [] ->
          record

        cidrs ->
          ips = Enum.reject(record.ip_addresses, &AliasPolicy.broadcast_ip?(&1, cidrs))
          %{record | ip_addresses: ips}
      end
    end)
  end

  defp grouped_alias_updates(records) do
    records
    |> Enum.group_by(& &1.device_id)
    |> Enum.map(fn {device_id, grouped} -> build_grouped_alias_update(device_id, grouped) end)
  end

  defp persist_alias_events([], _actor), do: :ok

  defp persist_alias_events(grouped_updates, actor) do
    updates =
      grouped_updates
      |> Enum.reject(&(map_size(&1.metadata) == 0))
      |> Enum.map(&Map.drop(&1, [:role, :candidate_ips]))

    if updates == [] do
      :ok
    else
      confirm_threshold =
        Application.get_env(:serviceradar_core, :identity_alias_confirm_threshold, 3)

      {:ok, _events} =
        AliasEvents.process_and_persist(
          updates,
          actor: actor,
          confirm_threshold: confirm_threshold
        )

      :ok
    end
  rescue
    e ->
      Logger.warning("Mapper alias state processing raised: #{inspect(e)}")
      :ok
  end

  defp ensure_candidate_devices_safe([], _records, _actor), do: :ok

  defp ensure_candidate_devices_safe(entries, records, actor) do
    ensure_candidate_devices(entries, actor, records: records)
  rescue
    e ->
      Logger.warning("Mapper candidate device seeding raised: #{inspect(e)}")
      :ok
  end

  defp build_grouped_alias_update(device_id, grouped) do
    latest_ts = grouped_latest_timestamp(grouped)
    partition = grouped_partition(grouped)
    known_cidrs = grouped_known_cidrs(grouped)
    current_ip = primary_device_ip(grouped, known_cidrs)
    role = infer_device_role(grouped, current_ip, known_cidrs)
    stable_interface_ips = grouped_stable_interface_ips(grouped, current_ip, known_cidrs)
    mismatched_device_ips = grouped_mismatched_device_ips(grouped, current_ip, known_cidrs)
    alias_ips = alias_ips_for_role(role.role, current_ip, stable_interface_ips, known_cidrs)

    candidate_ips =
      candidate_ips_for_role(role.role, stable_interface_ips, mismatched_device_ips, alias_ips)

    # Addresses on this device's own interfaces that did NOT become identity
    # aliases. For a router alias_ips already covers them, so this is empty;
    # for every other role it is the set that used to be silently dropped (and
    # before that, minted as phantom devices -- see candidate_ips_for_role/4).
    interface_ips =
      stable_interface_ips
      |> Enum.reject(&(&1 in alias_ips))
      |> cap_interface_ips(device_id)

    warn_on_large_identity_alias_set(device_id, alias_ips)

    metadata =
      build_alias_metadata(alias_ips, latest_ts, role, candidate_ips, interface_ips)

    %{
      device_id: device_id,
      partition: partition,
      ip: current_ip,
      timestamp: latest_ts,
      metadata: metadata,
      role: role,
      candidate_ips: candidate_ips
    }
  end

  defp grouped_latest_timestamp(grouped) do
    grouped
    |> Enum.map(& &1.timestamp)
    |> Enum.reject(&is_nil/1)
    |> Enum.max(fn -> DateTime.utc_now() end)
  end

  defp grouped_partition(grouped) do
    grouped
    |> Enum.map(& &1.partition)
    |> Enum.reject(&is_nil/1)
    |> List.first() || "default"
  end

  defp grouped_known_cidrs(grouped) do
    grouped
    |> Enum.flat_map(fn record ->
      AliasPolicy.interface_known_cidrs(
        Map.get(record, :ip_addresses),
        Map.get(record, :metadata)
      )
    end)
    |> Enum.uniq()
  end

  defp grouped_stable_interface_ips(grouped, current_ip, known_cidrs) do
    grouped
    |> Enum.filter(&(normalize_alias_ip(&1.device_ip) == current_ip))
    |> Enum.flat_map(&List.wrap(&1.ip_addresses))
    |> Enum.map(&normalize_alias_ip/1)
    |> Enum.filter(&valid_alias_ip?(&1, known_cidrs))
    |> Enum.reject(&(&1 == current_ip))
    |> Enum.uniq()
  end

  defp grouped_mismatched_device_ips(grouped, current_ip, known_cidrs) do
    grouped
    |> Enum.map(&normalize_alias_ip(&1.device_ip))
    |> Enum.filter(&valid_alias_ip?(&1, known_cidrs))
    |> Enum.reject(&(&1 == current_ip))
    |> Enum.uniq()
  end

  # Upper bound on how many `:interface_ip` rows one device may accumulate.
  #
  # Nothing else bounds this: there is no cap in the writer, no constraint in the
  # schema, no limit on the read action, and the UI renders the rows in an
  # un-streamed table. A device reporting one address per interface would produce
  # a row per interface -- the largest switch on farm01 enumerates 239.
  #
  # 64 is chosen to sit above real L3 topologies (a core router with per-VLAN
  # SVIs lands in the dozens) and below pathological ones. These are
  # observational records, not identity, so dropping the tail costs visibility
  # rather than correctness -- which is exactly why the cap goes here and not on
  # `:ip`.
  @max_interface_ip_aliases 64

  # Above this many IDENTITY aliases on one device, something is probably wrong --
  # a merge has over-collapsed, or a shared address is being treated as identity.
  # Deliberately a warning and not a cap: dropping an identity alias would change
  # which device an address resolves to, which is a correctness change, whereas
  # too many is a signal worth surfacing rather than silently trimming.
  @large_identity_alias_warning 32

  @doc """
  Caps and stably orders the interface addresses recorded for one device.

  Public as a testable seam, like `role_for_metrics/1` and
  `candidate_ips_for_role/4`: the stability property (same input set always
  yields the same retained subset) is the part worth pinning, and it is invisible
  from the outside.
  """
  def cap_interface_ips(ips, device_id) do
    # Sorted before truncating so the retained set is STABLE across runs. An
    # arbitrary subset would differ run to run, and the aliases would churn --
    # created, gone stale, recreated -- which is worse than a smaller stable set.
    sorted = Enum.sort(ips)

    if length(sorted) > @max_interface_ip_aliases do
      Logger.warning(
        "Capping interface_ip aliases for #{device_id}: " <>
          "#{length(sorted)} addresses observed, keeping #{@max_interface_ip_aliases}"
      )

      Enum.take(sorted, @max_interface_ip_aliases)
    else
      sorted
    end
  end

  defp warn_on_large_identity_alias_set(device_id, alias_ips) do
    count = length(alias_ips)

    if count > @large_identity_alias_warning do
      Logger.warning(
        "Device #{device_id} has #{count} identity ip aliases, which is unusually many -- " <>
          "check for an over-merge or a shared address being treated as identity"
      )
    end

    :ok
  end

  @doc """
  Which addresses become identity (`:ip`) aliases for a mapper-discovered device.

  Public as a testable seam: this is the mapper producer of alias evidence.
  GitHub #4022 / #5743 require this path to be proven independently of `AliasPolicy`
  and of `AliasEvents.process_and_persist/2`. A test of `valid_alias_ip?/1`
  alone does not prove the mapper still consults it here.
  """
  def alias_ips_for_role(role, current_ip, stable_interface_ips, known_cidrs \\ []),
    do: do_alias_ips_for_role(role, current_ip, stable_interface_ips, known_cidrs)

  defp do_alias_ips_for_role("router", current_ip, stable_interface_ips, known_cidrs) do
    [current_ip | stable_interface_ips]
    |> Enum.filter(&valid_alias_ip?(&1, known_cidrs))
    |> Enum.uniq()
  end

  defp do_alias_ips_for_role(_role, current_ip, _stable_interface_ips, known_cidrs) do
    if valid_alias_ip?(current_ip, known_cidrs), do: [current_ip], else: []
  end

  @doc """
  Which addresses seen alongside a device should be seeded as separate devices.

  Public as a testable seam: the distinction between a device's own interface
  addresses and genuinely different neighbours is the whole correctness question
  here, and getting it wrong mints duplicate device records.
  """
  def candidate_ips_for_role(role, stable_interface_ips, mismatched_device_ips, alias_ips),
    do: do_candidate_ips_for_role(role, stable_interface_ips, mismatched_device_ips, alias_ips)

  defp do_candidate_ips_for_role(
         "router",
         _stable_interface_ips,
         _mismatched_device_ips,
         _alias_ips
       ), do: []

  # `stable_interface_ips` are addresses on THIS device's own interfaces
  # (grouped_stable_interface_ips/2 filters to records whose device_ip is the
  # device being processed). They are never candidates for a SEPARATE device,
  # whatever the role: a device cannot be its own neighbour.
  #
  # They used to be included here, and the router clause above was the only thing
  # preventing the consequence. For any other role the device's own addresses
  # fell through to ensure_candidate_devices/2, and because non-routers receive
  # no interface-derived aliases there was no alias to suppress them either --
  # so ensure_candidate_devices/2 found no device and no alias at that address and
  # minted a phantom.
  #
  # Observed on farm01: switch `switchcff8f2` (sr:f3f0e473, 192.168.2.55) reports
  # its out-of-band management address 192.168.1.143 on an `oob` interface, and
  # that address became sr:eab6cd98 -- a second device record with no hostname
  # and no MAC, tagged identity_source=mapper_client_ip_candidate_seed. One
  # physical switch, two records.
  #
  # `mismatched_device_ips` stay: those are other device_ips seen in the same
  # group, i.e. genuinely different devices, which is what this seeding is for.
  defp do_candidate_ips_for_role(_role, _stable_interface_ips, mismatched_device_ips, alias_ips) do
    mismatched_device_ips
    |> Enum.reject(&(&1 in alias_ips))
    |> Enum.uniq()
  end

  defp build_alias_metadata([], _timestamp, _role, _candidate_ips, _interface_ips), do: %{}

  defp build_alias_metadata(alias_ips, timestamp, role, candidate_ips, interface_ips) do
    ts_string =
      timestamp
      |> DateTime.truncate(:second)
      |> DateTime.to_iso8601()

    alias_ips
    |> Enum.reduce(%{}, fn ip, acc ->
      Map.put(acc, "ip_alias:#{ip}", ts_string)
    end)
    # A DIFFERENT key prefix, producing a DIFFERENT alias_type. These addresses
    # are recorded so they are attributable to the device rather than orphaned,
    # but `:interface_ip` is not consulted by any identity reader, so they cannot
    # merge devices. Interface tables carry addresses that several devices
    # legitimately share -- VRRP/HSRP virtual IPs, EVPN anycast gateways, cluster
    # VIPs, Junos internals like 10.0.0.4 -- and merge_audit already holds 212
    # alias-driven merges, so routing these to `ip_alias:` would be feeding a
    # mechanism with a demonstrated failure mode.
    |> then(fn acc ->
      Enum.reduce(interface_ips, acc, fn ip, inner ->
        Map.put(inner, "interface_ip_alias:#{ip}", ts_string)
      end)
    end)
    |> Map.put("_alias_last_seen_at", ts_string)
    |> Map.put("_alias_last_seen_ip", List.first(alias_ips))
    |> Map.put("_device_role", role.role)
    |> Map.put("_device_role_confidence", role.confidence)
    |> Map.put("_device_role_source", role.source)
    |> Map.put("_candidate_ip_count", length(candidate_ips))
  end

  defp normalize_alias_ip(value) when is_binary(value), do: String.trim(value)
  defp normalize_alias_ip(_), do: nil

  defp primary_device_ip(records, known_cidrs) do
    records
    |> Enum.map(&normalize_alias_ip(&1.device_ip))
    |> Enum.filter(&valid_alias_ip?(&1, known_cidrs))
    |> Enum.frequencies()
    |> Enum.max_by(fn {_ip, count} -> count end, fn -> {nil, 0} end)
    |> elem(0)
  end

  defp infer_device_role(grouped, current_ip, known_cidrs) do
    grouped
    |> device_role_metrics(current_ip, known_cidrs)
    |> role_for_metrics()
  end

  @doc """
  Scores the role candidates for an already-computed metrics map.

  Public as a testable seam: `infer_device_role/3` needs a set of interface
  records to derive metrics from, which makes the scoring rules themselves
  awkward to pin down. The rules are a cliff-edged heuristic where the
  interesting behaviour lives at exact boundaries, so they are worth asserting
  directly rather than through fixtures.
  """
  def role_for_metrics(metrics) do
    {best_role, best_score} =
      Enum.max_by(role_candidates(metrics), fn {_role, score} -> score end)

    if best_score < @role_score_threshold do
      %{role: "unknown", confidence: best_score, source: "mapper_role_heuristic_v1"}
    else
      %{role: best_role, confidence: best_score, source: "mapper_role_heuristic_v1"}
    end
  end

  defp device_role_metrics(grouped, current_ip, known_cidrs) do
    stable_records = Enum.filter(grouped, &(normalize_alias_ip(&1.device_ip) == current_ip))

    %{
      device_ip_count: device_ip_count(grouped, known_cidrs),
      stable_l3_alias_count: stable_l3_alias_count(stable_records, current_ip, known_cidrs),
      bridge_like_count: count_interface_kinds(grouped, ["bridge", "virtual", "tunnel"]),
      physical_like_count: count_interface_kinds(grouped, ["physical", "aggregate"]),
      wireless_like_count: wireless_like_count(grouped)
    }
  end

  defp device_ip_count(grouped, known_cidrs) do
    grouped
    |> Enum.map(&normalize_alias_ip(&1.device_ip))
    |> Enum.filter(&valid_alias_ip?(&1, known_cidrs))
    |> Enum.uniq()
    |> length()
  end

  defp stable_l3_alias_count(stable_records, current_ip, known_cidrs) do
    stable_records
    |> Enum.flat_map(&List.wrap(&1.ip_addresses))
    |> Enum.map(&normalize_alias_ip/1)
    |> Enum.filter(&valid_alias_ip?(&1, known_cidrs))
    |> Enum.reject(&(&1 == current_ip))
    |> Enum.uniq()
    |> length()
  end

  defp count_interface_kinds(grouped, kinds) when is_list(kinds) do
    Enum.count(grouped, fn record ->
      kind = String.downcase(to_string(record.interface_kind || ""))
      kind in kinds
    end)
  end

  defp wireless_like_count(grouped) do
    Enum.count(grouped, fn record ->
      if_name = String.downcase(to_string(record.if_name || ""))
      String.starts_with?(if_name, "wl") or String.contains?(if_name, "wlan")
    end)
  end

  defp role_candidates(metrics) do
    [
      {"router", router_role_score(metrics)},
      {"ap_bridge", ap_bridge_role_score(metrics)},
      {"switch_l2", switch_l2_role_score(metrics)},
      {"host", host_role_score(metrics)}
    ]
  end

  defp router_role_score(metrics) do
    0
    |> add_score(metrics.stable_l3_alias_count >= 3, 55)
    |> add_score(metrics.device_ip_count == 1, 20)
    |> add_score(metrics.physical_like_count > 0, 10)
  end

  defp ap_bridge_role_score(metrics) do
    0
    |> add_score(metrics.device_ip_count >= 3, 45)
    |> add_score(metrics.wireless_like_count > 0, 30)
    |> add_score(metrics.bridge_like_count > 0, 20)
    |> add_score(metrics.stable_l3_alias_count <= 1, 10)
  end

  defp switch_l2_role_score(metrics) do
    0
    # Requires L2 EVIDENCE, not merely the absence of L3. Without the
    # physical_like_count guard this term plus device_ip_count == 1 reached 55 on
    # its own, so any single-homed device with no aliases scored switch_l2 with
    # nothing switch-like about it: demo classified a 2-interface MikroTik --
    # whose own SNMP type is "Router" -- as switch_l2@55.
    |> add_score(metrics.stable_l3_alias_count == 0 and metrics.physical_like_count >= 8, 35)
    # A switch with strong L2 evidence keeps its role when it picks up one or
    # two L3 aliases -- an out-of-band management address, or a global IPv6 now
    # that ipAddressTable is walked. Without this the 35 above is all-or-nothing:
    # a single alias dropped a switch from 75 to 40, below the threshold, and the
    # best alternative (host, 45) is also below it, so the device landed on
    # "unknown" until the count reached 3 and router took over. The dead zone was
    # two counts wide.
    #
    # Deliberately +25, not +35: at +35 the term clears the threshold without
    # `device_ip_count == 1`, which would also promote devices seen under several
    # device_ips -- exactly the split-record shape, where the right fix is
    # identity merging rather than a role that hides it. 65 also reads honestly
    # as less confident than the 75 a zero-alias switch earns.
    #
    # The two alias terms are disjoint only by their literal bounds (== 0 versus
    # 1..2). Widening either without narrowing the other makes both fire and
    # scores a zero-alias switch BELOW today's 75. Keep them disjoint.
    |> add_score(
      metrics.stable_l3_alias_count in 1..2 and metrics.physical_like_count >= 8 and
        metrics.wireless_like_count == 0,
      25
    )
    |> add_score(metrics.device_ip_count == 1, 20)
    |> add_score(metrics.physical_like_count >= 8, 20)
  end

  # Reachable as of this change. The terms previously totalled 20+15+10 = 45
  # against a threshold of 50, so no input could produce the role and a genuine
  # single-homed host scored "unknown" -- or worse, switch_l2, once that term is
  # understood (see above). Being NOT port-dense is positive evidence for a host,
  # so it is scored rather than merely not penalised.
  #
  # Modelled over the realistic parameter space before changing: 100 of 1215
  # cells move, as 30 unknown -> host, 20 switch_l2 -> host, and 50 confidence
  # adjustments within "unknown". NO device loses a role to unknown, real
  # switches are untouched, and the alias 1..2 case from the switch dead-zone fix
  # is preserved.
  defp host_role_score(metrics) do
    0
    |> add_score(metrics.stable_l3_alias_count <= 1, 25)
    |> add_score(metrics.device_ip_count == 1, 20)
    |> add_score(metrics.bridge_like_count == 0, 10)
    |> add_score(metrics.physical_like_count < 8, 10)
  end

  defp add_score(score, true, add), do: score + add
  defp add_score(score, false, _add), do: score

  @doc false
  # Writes each grouped device's inferred role into its metadata when it changed.
  # The current metadata of every device in the batch is read in one query per
  # chunk; only a device whose role keys differ is written, and that write still
  # goes through the per-device merge below.
  @spec persist_role_metadata([%{device_id: String.t(), role: map()}], term()) :: :ok
  def persist_role_metadata([], _actor), do: :ok

  def persist_role_metadata(updates, actor) do
    current = current_device_metadata(Enum.map(updates, & &1.device_id))

    to_write =
      Enum.filter(updates, fn %{device_id: device_id, role: role} ->
        case Map.fetch(current, device_id) do
          {:ok, metadata} -> role_metadata_changed?(metadata, role)
          :error -> false
        end
      end)

    cond do
      to_write == [] ->
        :ok

      Repo.in_transaction?() ->
        Enum.each(to_write, fn %{device_id: device_id, role: role} ->
          write_role_metadata(device_id, role, actor)
        end)

      true ->
        persist_role_metadata_fenced(to_write, actor)
    end
  end

  defp persist_role_metadata_fenced(to_write, actor) do
    run_test_hook(:mapper_role_before_pin)
    pins = Fence.pin_batch(Enum.map(to_write, & &1.device_id))
    {pins, retained} = Fence.take_retained(pins, :mapper_role_metadata)
    {pins, absent} = take_absent_pins(pins, :mapper_role_metadata)
    withheld = MapSet.union(retained, absent)

    if map_size(pins) > 0 do
      _ =
        Fence.fenced_write(pins, :mapper_role_metadata, fn stale ->
          to_write
          |> Enum.reject(fn %{device_id: device_id} ->
            MapSet.member?(withheld, device_id) or MapSet.member?(stale, device_id)
          end)
          |> Enum.each(fn %{device_id: device_id, role: role} ->
            write_role_metadata(device_id, role, actor)
          end)

          {:ok, :ok}
        end)
    end

    :ok
  rescue
    e ->
      Logger.warning("Fenced role metadata persistence failed: #{inspect(e)}")
      :ok
  end

  defp current_device_metadata(device_ids) do
    device_ids
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.chunk_every(@batch_lookup_chunk_size)
    |> Enum.reduce(%{}, fn chunk, acc ->
      from(d in Device,
        where: d.uid in ^chunk and is_nil(d.deleted_at),
        select: {d.uid, d.metadata}
      )
      |> Repo.all()
      |> Map.new(fn {uid, metadata} -> {uid, Map.new(metadata || %{})} end)
      |> Map.merge(acc)
    end)
  rescue
    e ->
      Logger.warning("Failed to read device metadata for role inference: #{inspect(e)}")
      %{}
  end

  defp role_metadata(role) do
    %{
      "device_role" => role.role,
      "device_role_confidence" => role.confidence,
      "device_role_source" => role.source
    }
  end

  defp role_metadata_changed?(metadata, role) do
    Map.merge(metadata, role_metadata(role)) != metadata
  end

  # The role keys ride on the device's type group (AttributeStrength): the
  # mapper's role is SNMP-tier evidence, so it never replaces a platform
  # inventory's role (a hypervisor node the heuristic scores as `host` keeps
  # `hypervisor`, and its Proxmox plugin item keeps target_kind pve_host), and a
  # role-only write leaves the stored type and type_id alone. One ranked UPDATE,
  # merged in the database, so a concurrent writer's keys are not carried back.
  defp write_role_metadata(device_id, role, _actor) do
    case RankedAttributeWrite.write(
           device_id,
           %{type_metadata: role_metadata(role)},
           %{"type" => AttributeStrength.tag("type", :snmp, "mapper")}
         ) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "Failed to persist device role metadata for #{device_id}: #{inspect(reason)}"
        )

        :ok
    end
  rescue
    e ->
      Logger.warning("Failed to persist device role metadata for #{device_id}: #{inspect(e)}")
      :ok
  end

  # One {ip, partition, source_device_id} entry per candidate, in update order.
  # The first update to name an address in a partition owns it, as it did when
  # the updates were processed one after another.
  defp candidate_entries(updates) do
    updates
    |> Enum.flat_map(fn update ->
      update.candidate_ips
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.map(&{&1, update.partition, update.device_id})
    end)
    |> Enum.uniq_by(fn {ip, partition, _source} -> {ip, partition} end)
  end

  @doc """
  Whether an address may be seeded as a candidate device.

  Public as a testable seam. The rule is the same one aliases use: an address
  every device has (loopback, link-local, unspecified) identifies nothing, so a
  device record at that address describes nothing.
  """
  def candidate_device_address?(ip), do: AliasPolicy.valid_alias_ip?(ip)

  defp seedable_candidate_address?(ip) do
    if candidate_device_address?(ip) do
      true
    else
      # Never mint a device for an address that cannot identify one. AliasPolicy
      # rejects loopback, unspecified, and link-local (fe80::/10, 169.254/16) --
      # every device has those, so a device record "at" one of them describes
      # nothing.
      #
      # Observed: 169.254.0.1, an APIPA address reported on switchcff8f2's own
      # interface, became device sr:b53d5a38 with no hostname and no MAC. Worse,
      # it was self-sustaining -- once the record existed, sweep picked it up as
      # a target (the record carries sweep_consecutive_failures) and revived it
      # through the undelete path, clearing the deleted_reason. Deleting it by
      # hand was not enough while something kept re-creating it.
      Logger.debug("Skipping candidate device for unroutable address #{ip}")
      false
    end
  end

  @doc false
  # Seeds a provisional device for each candidate address that no live device
  # holds and no alias in its partition resolves. The device-IP and alias
  # lookups for the whole batch run as one query per chunk; creation stays per
  # address. Entries are handled in order, and an address created for one entry
  # is held for the entries after it, exactly as a fresh per-address lookup
  # would have found it.
  #
  # `:alias_reader` replaces the batched alias read, so a test can make it fail
  # and observe the per-address fallback. `:records` are the interface records the
  # entries came from; those polled at a candidate address name its observers.
  @spec ensure_candidate_devices([{String.t(), String.t() | nil, String.t()}], term(), keyword()) ::
          :ok
  def ensure_candidate_devices(entries, actor, opts \\ []) do
    alias_reader = Keyword.get(opts, :alias_reader, &alias_rows_by_ip/2)
    records = Keyword.get(opts, :records, [])

    entries =
      for {ip, partition, source} <- entries,
          seedable_candidate_address?(ip),
          do: {ip, normalize_partition(partition), source}

    chunks =
      entries
      |> Enum.map(&elem(&1, 0))
      |> Enum.uniq()
      |> Enum.chunk_every(@batch_lookup_chunk_size)

    held =
      for ips <- chunks,
          ip <-
            Repo.all(
              from(d in Device, where: is_nil(d.deleted_at) and d.ip in ^ips, select: d.ip)
            ),
          into: MapSet.new(),
          do: ip

    registered =
      for ips <- chunks,
          {_, ip, uid, partition} <- Repo.all(topology_identifiers([], ips)),
          canonical_topology_uid?(normalize_string(uid)),
          into: MapSet.new(),
          do: {normalize_partition(partition), ip}

    entries =
      Enum.reject(entries, fn {ip, partition, _} ->
        MapSet.member?(held, ip) or MapSet.member?(registered, {partition, ip})
      end)

    unheld_ips = entries |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
    alias_rows = alias_reader.(unheld_ips, actor)

    _held =
      Enum.reduce(entries, MapSet.new(), fn {ip, partition, source_device_id}, held ->
        if MapSet.member?(held, ip) do
          held
        else
          case resolve_alias_device_uid(ip, partition, alias_rows, actor) do
            {:ok, alias_uid} when is_binary(alias_uid) and alias_uid != "" ->
              Logger.debug("Mapper candidate IP #{ip} already mapped via alias #{alias_uid}")
              held

            _ ->
              _ = create_candidate_device_for_ip(ip, partition, source_device_id, records, actor)
              MapSet.put(held, ip)
          end
        end
      end)

    :ok
  end

  defp create_candidate_device_for_ip(ip, partition, source_device_id, records, actor) do
    with {:ok, uid} <- resolve_device_uid_via_dire(ip, partition, [], actor) do
      reported_by = records_for_device_ip(ip, records)

      metadata = %{
        "identity_state" => "provisional",
        "identity_source" => "mapper_client_ip_candidate_seed",
        "candidate_from_device_id" => source_device_id
      }

      # DIRE resolved the candidate IP onto a known identity — reuse it through its lifecycle.
      with :new <-
             retained_mapper_uid(
               sighting_entry(
                 uid,
                 ip,
                 partition,
                 [],
                 metadata,
                 reported_by,
                 &reported_interface_macs/1
               ),
               %{},
               %{},
               actor
             ) do
        attrs = %{
          uid: uid,
          ip: ip,
          partition: partition,
          discovery_sources: ["mapper"],
          metadata: metadata
        }

        case create_fenced_provisional_device(uid, ip, attrs, :mapper_candidate_seed, actor) do
          {:ok, created_uid} ->
            Logger.info("Mapper created candidate device #{created_uid} for filtered IP #{ip}")
            {:ok, created_uid}

          {:error, reason} ->
            Logger.warning(
              "Failed to create mapper candidate device for #{ip}: #{inspect(reason)}"
            )

            {:error, reason}
        end
      end
    end
  end

  @doc """
  Whether an address may be recorded as a device alias.

  Delegates to `ServiceRadar.Identity.AliasPolicy`, which is shared with the
  AliasEvents producer so both enforce one rule. Kept public because tests and
  callers in this module reference it directly.
  """
  def valid_alias_ip?(value, known_cidrs \\ []),
    do: AliasPolicy.valid_alias_ip?(value, known_cidrs)

  # Resolve each polled device to its record.
  #
  # The agent sends device_id as "partition:ip", but Device.uid is "sr:<uuid>", so every poll
  # has to be resolved. A polled device is identified by the MACs its own interfaces report
  # (Interface Identifiers Belong To Their Device), never by the address it was polled at: DHCP
  # moves addresses between devices, so the live record holding the polled address, or a
  # confirmed alias of it, may describe a different device (Address Is Evidence, Not Identity).
  # Attaching by address put one device's interface table, and its `:interface_mac` claims, on
  # another device's record, and those claims unlock merges in `AliasGuard.same_chassis?/5`.
  #
  # The address is evidence only: it breaks a tie between records the MACs identify, and it is
  # all there is for a device that reports no identity MAC.
  defp resolve_device_ids([], _actor), do: []

  defp resolve_device_ids(records, actor) do
    records
    |> Enum.group_by(&normalize_partition(&1.partition))
    |> Enum.flat_map(fn {partition, group} ->
      resolve_partition_devices(group, partition, actor)
    end)
  end

  defp resolve_partition_devices(records, partition, actor) do
    device_ips =
      records
      |> Enum.map(& &1.device_ip)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    {mac_ips, address_ips} =
      Enum.split_with(device_ips, &(derive_identity_macs(&1, records) != []))

    # Live holders of the polled addresses: address evidence, never identity.
    holders = lookup_device_uids_by_ip(device_ips, partition)
    address_holders = Map.merge(holders, registered_ip_uids(address_ips, partition))

    ip_to_uid =
      mac_ips
      |> resolve_devices_by_macs(records, holders, actor)
      |> resolve_devices_by_address(address_ips, records, address_holders, actor)

    # Update records with resolved device_ids, filtering out those we can't resolve
    records
    |> Enum.map(fn record ->
      case Map.get(ip_to_uid, record.device_ip) do
        nil ->
          Logger.debug("No device found for interface IP: #{record.device_ip}")
          nil

        device_uid ->
          %{record | device_id: device_uid}
      end
    end)
    |> Enum.reject(&is_nil/1)
  end

  # A device that reported no identity MAC: the address is the only evidence. It attaches to
  # the live holder of the address, then to a confirmed alias holder, and otherwise DIRE creates
  # an address-seeded device. No interface MAC is claimed on this path (the claims come from the
  # same interfaces as the identity MACs, and there are none).
  defp resolve_devices_by_address(ip_to_uid, [], _records, _holders, _actor), do: ip_to_uid

  defp resolve_devices_by_address(ip_to_uid, device_ips, records, holders, actor) do
    parent_ips = management_parent_ips(records)

    Enum.reduce(device_ips, ip_to_uid, fn device_ip, acc ->
      case Map.get(holders, device_ip) do
        uid when is_binary(uid) ->
          Map.put(acc, device_ip, uid)

        _ ->
          partition = partition_for_device_ip(device_ip, records)
          put_alias_or_created_uid(acc, device_ip, partition, records, parent_ips, actor)
      end
    end)
  end

  defp put_alias_or_created_uid(acc, device_ip, partition, records, parent_ips, actor) do
    case find_device_uid_by_alias(device_ip, partition, actor) do
      {:ok, alias_uid} when is_binary(alias_uid) and alias_uid != "" ->
        Logger.info("Mapper resolved device #{alias_uid} for IP #{device_ip} via alias state")
        Map.put(acc, device_ip, alias_uid)

      _ ->
        case create_device_for_ip(device_ip, records, acc, parent_ips, actor) do
          {:ok, device_uid} ->
            Map.put(acc, device_ip, device_uid)

          {:error, reason} ->
            Logger.warning(
              "Failed to create device for mapper-discovered IP #{device_ip}: #{inspect(reason)}"
            )

            acc
        end
    end
  end

  # An address-seeded device for a poll that reported no identity MAC. The UID decision
  # belongs to DIRE: resolution consults alias states and the merge-audit canonical mapping
  # before falling back to the deterministic address seed.
  defp create_device_for_ip(device_ip, records, ip_to_uid, parent_ips, actor) do
    partition = partition_for_device_ip(device_ip, records)

    with {:ok, device_uid} <- resolve_device_uid_via_dire(device_ip, partition, [], actor) do
      reported_by = records_for_device_ip(device_ip, records)

      entry =
        sighting_entry(
          device_uid,
          device_ip,
          partition,
          [],
          address_seed_metadata(),
          reported_by,
          &reported_interface_macs/1
        )

      with :new <- retained_mapper_uid(entry, parent_ips, ip_to_uid, actor) do
        create_address_seeded_device(entry, parent_ips, ip_to_uid, actor)
      end
    end
  end

  defp address_seed_metadata,
    do: %{"identity_state" => "provisional", "identity_source" => "mapper_ip_seed"}

  # Weak (address or sighting) evidence for a resolved uid. It never adopts an
  # address holder or stamps an identity observation the way a polled MAC does.
  # `reported_by` holds the interface or topology records the evidence came from, and
  # `reported_macs` reads the MACs a job's records report, which are not identity evidence.
  defp sighting_entry(uid, device_ip, partition, macs, metadata, reported_by, reported_macs),
    do: %{
      uid: uid,
      device_ip: device_ip,
      partition: partition,
      macs: macs,
      reported_macs: reported_macs,
      metadata: metadata,
      reported_by: reported_by,
      strong: false
    }

  # A neighbor's chassis MAC, where the record's pairing of address and MAC is trusted.
  defp reported_neighbor_macs(record) do
    mac = normalize_mac(record.neighbor_chassis_id)
    if mac && endpoint_ip_mac_bind_allowed?(record.metadata), do: [mac], else: []
  end

  # Every record polled at the address: a batch can carry several jobs that reached it.
  defp records_for_device_ip(device_ip, records) do
    address = normalize_alias_ip(device_ip)
    Enum.filter(records, &(normalize_alias_ip(&1.device_ip) == address))
  end

  defp sighting_metadata(metadata, source_device_id) do
    metadata
    |> Map.put("identity_state", "provisional")
    |> Map.put("identity_source", "mapper_topology_sighting")
    |> Map.put("candidate_from_device_id", source_device_id)
  end

  # A resolved uid follows the same retained lifecycle as a MAC poll
  # (`polled_device_state/2`): live and restorable rows are reused, identity-purged
  # rows are rehydrated or succeeded through the guarded identity work, and protected
  # tombstones stay deleted. Only an unknown uid reaches the caller's own create.
  # Address-only evidence for a record that is not live is decided by the address's latest
  # holder: a live holder takes it, an operator's deletion there blocks it, and a later holder
  # decides in place of an older operator deletion the resolver fell back to.
  defp retained_mapper_uid(entry, parent_ips, context, actor) do
    device = Map.get(devices_by_uid([entry.uid], actor), entry.uid)
    holder = latest_address_holder(entry, device)

    cond do
      Device.operator_deleted?(holder) ->
        leave_deleted(holder)
        DeletedDevicePolls.record([{holder.uid, entry, entry.reported_by}], entry.reported_macs)
        {:error, :retained_tombstone}

      holder && (is_nil(holder.deleted_at) or Device.operator_deleted?(device)) ->
        retained_mapper_state(holder, %{entry | uid: holder.uid}, parent_ips, context, actor)

      true ->
        retained_mapper_state(device, entry, parent_ips, context, actor)
    end
  end

  defp retained_mapper_state(device, entry, parent_ips, context, actor) do
    case polled_device_state(device, actor) do
      :new ->
        :new

      {:existing, device} ->
        {:ok, device.uid}

      {:restored, device, _purged?} ->
        {:ok, device.uid}

      {:skip, blocking_uid} ->
        DeletedDevicePolls.record(
          [{blocking_uid, entry, entry.reported_by}],
          entry.reported_macs
        )

        {:error, :retained_tombstone}

      {:purged, device} ->
        commit_retained_identity(
          [{:rehydrate, device.uid, [{%{entry | uid: device.uid}, device}]}],
          parent_ips,
          context,
          actor
        )

      {:succeed, root, next, head, action, pins} ->
        commit_retained_identity(
          [{:succeed, root.uid, [{entry, root, next, head, action, pins}]}],
          parent_ips,
          context,
          actor
        )
    end
  end

  # A sighting of an address alone cannot tell a device an operator deleted from another one,
  # so it adds no record there while that deletion is the address's latest holder. Holders are
  # the primary holders and the confirmed IP alias holders in the entry's partition.
  defp latest_address_holder(_entry, %Device{deleted_at: nil}), do: nil

  defp latest_address_holder(%{macs: [], device_ip: ip, partition: partition}, _device) do
    partition = normalize_partition(partition)

    primary =
      Repo.all(from(d in Device, where: d.ip == ^ip and d.partition == ^partition))

    Enum.min_by(
      primary ++ alias_address_holders(ip, partition),
      &Device.address_holder_key/1,
      fn -> nil end
    )
  end

  defp latest_address_holder(_entry, _device), do: nil

  defp alias_address_holders(ip, partition) do
    if AliasPolicy.valid_alias_ip?(ip) do
      Repo.all(
        from(a in DeviceAliasState,
          join: d in Device,
          on: d.uid == a.device_id,
          where:
            a.alias_type == :ip and a.alias_value == ^ip and
              a.state in [:confirmed, :updated] and d.partition == ^partition,
          select: d
        )
      )
    else
      []
    end
  end

  defp commit_retained_identity(items, parent_ips, context, actor) do
    case commit_identity_work(items, parent_ips, context, DateTime.utc_now(), actor) do
      {[%{uid: uid} | _], _context} -> {:ok, uid}
      {[], _context} -> {:error, :identity_work_deferred}
    end
  end

  defp create_address_seeded_device(entry, parent_ips, ip_to_uid, actor) do
    %{uid: device_uid, device_ip: device_ip, partition: partition} = entry

    # If this IP appears as an interface address on another device, set management_device_id
    management_device_id = find_management_device_uid(device_ip, parent_ips, ip_to_uid)

    attrs =
      put_mapper_management_device(
        %{
          uid: device_uid,
          ip: device_ip,
          partition: partition,
          discovery_sources: ["mapper"],
          metadata: entry.metadata
        },
        management_device_id
      )

    case create_fenced_provisional_device(
           device_uid,
           device_ip,
           attrs,
           :mapper_address_seed,
           actor
         ) do
      {:ok, created_uid} ->
        Logger.info("Mapper created device #{created_uid} for IP #{device_ip}")

        if management_device_id && created_uid == device_uid do
          if Repo.in_transaction?() do
            NotificationQueue.after_commit(fn ->
              publish_stored_management_links([device_uid])
            end)
          else
            publish_stored_management_links([device_uid])
          end
        end

        {:ok, created_uid}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Devices that reported identity MACs are resolved by those MACs through DIRE (the Resolver:
  # every record owning one of the MACs, the merge policy for a split between them, and
  # AliasGuard at the polled address). The device row is then written: a new device through
  # the shared strong-identifier device write, an existing one moved to the polled address when
  # its recorded address is stale. MACs no record holds yet are registered to the device.
  defp resolve_devices_by_macs([], _records, _holders, _actor), do: %{}

  defp resolve_devices_by_macs(device_ips, records, holders, actor) do
    device_ips
    |> Enum.flat_map(&resolve_polled_device(&1, records, holders, actor))
    |> write_polled_devices(records, holders, actor)
    |> Map.new(fn polled ->
      register_unowned_macs(polled, actor)
      {polled.device_ip, polled.uid}
    end)
  end

  defp resolve_polled_device(device_ip, records, holders, actor) do
    partition = partition_for_device_ip(device_ip, records)

    # MAC evidence comes from physical/aggregate interfaces only (deterministic order). The
    # polling agent's `agent_id` on these records names the agent that performed the poll,
    # never the polled device, and is deliberately excluded from identity resolution and
    # registration (Polling Agent Exclusion).
    macs = derive_identity_macs(device_ip, records)

    # Address evidence breaks a tie: when the MACs name several records, the one holding the
    # polled address survives -- but only a holder the MACs themselves identify.
    preferred = holder_identified_by(Map.get(holders, device_ip), macs, partition)

    case resolve_device_uid_via_dire(device_ip, partition, macs, actor, preferred) do
      {:ok, uid} ->
        [%{device_ip: device_ip, partition: partition, macs: macs, uid: uid}]

      {:error, reason} ->
        Logger.warning(
          "Failed to resolve mapper-polled device at #{device_ip} by its interface MACs: " <>
            inspect(reason)
        )

        []
    end
  end

  defp holder_identified_by(nil, _macs, _partition), do: nil

  defp holder_identified_by(holder_uid, macs, partition) do
    if MapSet.member?(mac_owners(macs, partition), holder_uid), do: holder_uid
  end

  defp mac_owners(macs, partition) do
    macs
    |> mac_owner_rows(partition)
    |> MapSet.new(fn {_mac, device_uid} -> device_uid end)
  end

  defp mac_owner_rows([], _partition), do: []

  defp mac_owner_rows(macs, partition) do
    Repo.all(
      from(di in DeviceIdentifier,
        where: di.identifier_type == ^"mac",
        where: di.identifier_value in ^macs,
        where: di.partition == ^normalize_partition(partition),
        select: {di.identifier_value, di.device_id}
      )
    )
  rescue
    e ->
      Logger.warning("Mapper MAC owner lookup failed: #{inspect(e)}")
      []
  end

  defp write_polled_devices([], _records, _holders, _actor), do: []

  defp write_polled_devices(polled, records, holders, actor) do
    devices = devices_by_uid(Enum.map(polled, & &1.uid), actor)

    # One state per resolved uid, in poll order. A chain restore is reused for every later
    # address that resolved directly to that same uid; the preload above is from before the
    # restore and would otherwise still look deleted.
    states = polled_states(polled, devices, actor)

    {existing, restored, identity_purged, new, succeed} =
      Enum.reduce(polled, {[], [], [], [], []}, fn entry,
                                                   {existing, restored, identity_purged, new,
                                                    succeed} ->
        case Map.fetch!(states, entry.uid) do
          {:existing, device} ->
            {[
               {:existing, %{entry | uid: device.uid}, device}
               | existing
             ], restored, identity_purged, new, succeed}

          {:restored, device, purged?} ->
            {existing, [{%{entry | uid: device.uid}, device, purged?} | restored],
             identity_purged, new, succeed}

          {:purged, device} ->
            {existing, restored, [{%{entry | uid: device.uid}, device} | identity_purged], new,
             succeed}

          {:succeed, root, next, head, action, pins} ->
            {existing, restored, identity_purged, new,
             [{entry, root, next, head, action, pins} | succeed]}

          :new ->
            {existing, restored, identity_purged, [entry | new], succeed}

          {:skip, _blocking_uid} ->
            {existing, restored, identity_purged, new, succeed}
        end
      end)

    DeletedDevicePolls.record(
      for entry <- polled, {:skip, blocking_uid} <- [Map.fetch!(states, entry.uid)] do
        {blocking_uid, entry, records_for_device_ip(entry.device_ip, records)}
      end,
      &reported_interface_macs/1
    )

    # One observation time for the whole poll: a holder this poll also observed is not older
    # than the device moving onto its address, so it keeps the address.
    observed_at = DateTime.utc_now()

    observed =
      existing
      |> Enum.map(fn {:existing, _entry, device} -> device.uid end)
      |> Kernel.++(Enum.map(restored, fn {_entry, device, _purged?} -> device.uid end))

    stamp_identity_observed(observed, observed_at)

    Enum.each(existing, fn {:existing, entry, device} ->
      maybe_move_device_address(entry, device, records, observed_at, actor)
    end)

    kept = Enum.map(existing, fn {:existing, entry, _device} -> entry end)
    restored_entries = Enum.map(restored, fn {entry, _device, _purged?} -> entry end)

    context =
      holders
      |> Map.merge(Map.new(kept, &{&1.device_ip, &1.uid}))
      |> Map.merge(Map.new(restored_entries, &{&1.device_ip, &1.uid}))

    Enum.each(restored, fn {entry, device, _purged?} ->
      maybe_move_device_address(entry, device, records, observed_at, actor)
    end)

    parent_ips = management_parent_ips(records)

    {written, context} =
      commit_identity_work(
        identity_work_items(new, identity_purged, succeed),
        parent_ips,
        context,
        observed_at,
        actor
      )

    committed = kept ++ restored_entries ++ written
    publish_deferred_management(committed, parent_ips, context)
    committed
  end

  defp polled_states(polled, devices, actor) do
    {states, _memo} =
      polled
      |> Enum.map(& &1.uid)
      |> Enum.uniq()
      |> Enum.reduce({%{}, %{}}, fn uid, {states, memo} ->
        state =
          case Map.get(memo, uid) do
            %Device{} = device ->
              {:restored, device, not is_nil(device.identity_purged_at)}

            nil ->
              polled_device_state(Map.get(devices, uid), actor)
          end

        memo =
          case state do
            {:restored, %Device{} = device, _purged?} -> Map.put(memo, device.uid, device)
            _ -> memo
          end

        {Map.put(states, uid, state), memo}
      end)

    states
  end

  defp devices_by_uid(uids, actor) do
    Device
    |> Ash.Query.for_read(:read, %{include_deleted: true})
    |> Ash.Query.filter(uid in ^Enum.uniq(uids))
    |> Page.stream!(actor: actor)
    |> Map.new(&{&1.uid, &1})
  end

  # A poll of a device identified by the MACs its own interfaces report is an
  # identity-bearing observation of it (`DeviceWrites.observed_after?/2`), as an agent
  # check-in is. An address-seeded device (`create_address_seeded_device/4`) is not: nothing
  # but the address identifies it. The stamp only moves forward.
  defp stamp_identity_observed([], _observed_at), do: :ok

  defp stamp_identity_observed(uids, observed_at) do
    Repo.update_all(
      from(d in Device,
        where: d.uid in ^Enum.uniq(uids) and is_nil(d.deleted_at),
        where: is_nil(d.identity_observed_at) or d.identity_observed_at < ^observed_at
      ),
      set: [identity_observed_at: observed_at]
    )

    :ok
  end

  # What a resolved uid is: a device to write, an existing one to keep, or a tombstone.
  # Unpurged operator deletes, merge tombstones, and retained tombstones
  # (`Device.retained_reasons/0`) stay deleted. The Resolver
  # has already followed a merge. A restorable `system:` delete is restored in place, including
  # a purged one and one reached through the successor pointer. An identity-purged DIRE or
  # nil-actor tombstone, or one a person made without an operator reason, keeps that row and its
  # ordinal; rediscovery allocates a fresh successor. The walk continues only past those purged rows.
  # `{:skip, uid}` names the tombstone that keeps the resolved uid deleted.
  defp polled_device_state(nil, _actor), do: :new

  defp polled_device_state(%Device{deleted_at: nil} = device, _actor), do: {:existing, device}

  defp polled_device_state(%Device{deleted_by: "system:" <> _} = device, actor) do
    cond do
      not restorable_system_delete?(device.deleted_reason) ->
        purged_successor_state(device, actor)

      is_nil(device.identity_purged_at) ->
        restore_polled_device(device, actor)

      true ->
        {:purged, device}
    end
  end

  defp polled_device_state(%Device{} = device, actor), do: purged_successor_state(device, actor)

  defp purged_successor_state(%Device{} = device, actor) do
    if successor_eligible_purge?(device) do
      case plan_purged_successor(device, actor) do
        {:existing, successor} ->
          {:existing, successor}

        {:succeed, _, _, _, _, _} = planned ->
          planned

        {:restored, _, _} = restored ->
          restored

        {:purged, row} ->
          {:purged, row}

        {:skip, _uid} = skip ->
          leave_deleted(device)
          skip
      end
    else
      leave_deleted(device)
    end
  end

  defp successor_eligible_purge?(%Device{} = device) do
    not is_nil(device.deleted_at) and not is_nil(device.identity_purged_at) and
      device.deleted_reason != "merged" and not Device.retained_reason?(device.deleted_reason)
  end

  defp restorable_system_delete?("merged"), do: false
  defp restorable_system_delete?("dire_remediation" <> _), do: false
  defp restorable_system_delete?(reason), do: not Device.retained_reason?(reason)

  # The restored device keeps its recorded address unless another live device holds it now (the
  # address was leased again while the device was gone); then :restore clears it in the same
  # audited transition (ReleaseContestedAddress), and the ordinary address move takes the device
  # to the polled address.
  defp restore_polled_device(%Device{} = device, actor) do
    purged? = not is_nil(device.identity_purged_at)

    # An update built from the primary read cannot see a tombstoned row (StaleRecord); a bulk
    # update over an include_deleted query restores it in place, as MergeEngine's unmerge does.
    Device
    |> Ash.Query.for_read(:read, %{include_deleted: true})
    |> Ash.Query.filter(uid == ^device.uid and not is_nil(deleted_at))
    |> restore_purge_scope(purged?)
    |> Ash.bulk_update(:restore, %{},
      actor: actor,
      return_records?: true,
      return_errors?: true,
      strategy: [:atomic, :stream]
    )
    |> case do
      %Ash.BulkResult{status: :success, records: [restored | _]} ->
        Logger.info("Mapper restored device #{device.uid} deleted by #{device.deleted_by}")
        # A bulk update sends no notifications; hint readers of current device state.
        NotificationQueue.after_commit(fn ->
          DevicePubSub.broadcast_invalidated([restored.uid])
        end)

        {:restored, restored, purged?}

      result ->
        Logger.warning("Mapper could not restore device #{device.uid}: #{inspect(result)}")
        {:skip, device.uid}
    end
  end

  defp restore_purge_scope(query, true),
    do: Ash.Query.filter(query, not is_nil(identity_purged_at))

  defp restore_purge_scope(query, false), do: Ash.Query.filter(query, is_nil(identity_purged_at))

  defp purged_refill_kept?(uids, remap) do
    Enum.all?(uids, &(Map.get(remap, &1, &1) == &1)) and
      refilled_identity_count(uids) == length(uids)
  end

  defp refilled_identity_count(uids) do
    Repo.aggregate(
      from(d in Device,
        where: d.uid in ^uids and is_nil(d.deleted_at) and "mapper" in d.discovery_sources
      ),
      :count,
      :uid
    )
  end

  defp metadata_successor(%{metadata: metadata}) when is_map(metadata) do
    case Map.get(metadata, "_seed_successor") || Map.get(metadata, :_seed_successor) do
      uid when is_binary(uid) and uid != "" -> uid
      _ -> nil
    end
  end

  defp metadata_successor(_row), do: nil

  defp plan_purged_successor(%Device{} = root, actor) do
    head = metadata_successor(root)
    chain = successor_chain(root, head)

    case successor_rows(chain, actor) do
      {:ok, rows} ->
        {examined, decision} = choose_successor(chain, rows)
        pins = successor_pins(root, examined, rows)
        successor_decision(root, head, decision, pins, actor)

      {:error, reason} ->
        Logger.warning(
          "Mapper could not read purged identity successors for #{root.uid}: #{inspect(reason)}"
        )

        {:skip, root.uid}
    end
  end

  defp successor_chain(root, head) do
    origin = head || root.uid

    origin
    |> Stream.iterate(&Ids.reseeded_device_id/1)
    |> then(fn stream -> if is_nil(head), do: Stream.drop(stream, 1), else: stream end)
    |> Enum.take(@identity_successor_reads)
  end

  defp successor_pins(root, examined, rows) do
    examined
    |> Map.new(fn uid -> {uid, successor_pin(Map.get(rows, uid))} end)
    |> Map.put(root.uid, root.identity_revision)
  end

  defp successor_pin(nil), do: :absent
  defp successor_pin(%{identity_revision: revision}), do: revision

  defp successor_decision(root, head, {:create, next}, pins, _actor),
    do: {:succeed, root, next, head, :create, pins}

  defp successor_decision(root, head, {:progress, next}, pins, _actor),
    do: {:succeed, root, next, head, :progress, pins}

  defp successor_decision(_root, _head, {:existing, live}, _pins, _actor), do: {:existing, live}

  defp successor_decision(_root, _head, {:purged, row}, _pins, _actor), do: {:purged, row}

  defp successor_decision(_root, _head, {:restore, row}, _pins, actor),
    do: restore_polled_device(row, actor)

  defp successor_decision(_root, _head, {:skip, _uid} = skip, _pins, _actor), do: skip

  defp successor_rows(uids, actor) do
    Device
    |> Ash.Query.for_read(:read, %{include_deleted: true})
    |> Ash.Query.filter(uid in ^uids)
    |> Ash.read(actor: actor, page: [limit: length(uids)])
    |> Page.unwrap()
    |> case do
      {:ok, rows} -> {:ok, Map.new(rows, &{&1.uid, &1})}
      {:error, _reason} = error -> error
    end
  end

  defp choose_successor(chain, rows) do
    chain
    |> Enum.reduce_while({[], :exhausted}, fn uid, {seen, _decision} ->
      seen = [uid | seen]

      case Map.get(rows, uid) do
        nil ->
          {:halt, {seen, {:create, uid}}}

        %Device{deleted_at: nil} = live ->
          {:halt, {seen, {:existing, live}}}

        %Device{} = row ->
          cond do
            restorable_system_row?(row) ->
              {:halt, {seen, restorable_chain_target(row)}}

            successor_eligible_purge?(row) ->
              {:cont, {seen, :exhausted}}

            true ->
              {:halt, {seen, {:skip, uid}}}
          end
      end
    end)
    |> case do
      {seen, :exhausted} ->
        {Enum.reverse(seen), {:progress, Ids.reseeded_device_id(List.last(chain))}}

      {seen, decision} ->
        {Enum.reverse(seen), decision}
    end
  end

  defp restorable_system_row?(%Device{
         deleted_at: deleted,
         deleted_by: "system:" <> _,
         deleted_reason: reason
       })
       when not is_nil(deleted) do
    restorable_system_delete?(reason)
  end

  defp restorable_system_row?(_row), do: false

  defp restorable_chain_target(%Device{identity_purged_at: purged} = row) when not is_nil(purged),
    do: {:purged, row}

  defp restorable_chain_target(%Device{} = row), do: {:restore, row}

  defp identity_work_items(new, identity_purged, succeed) do
    creates =
      new
      |> Enum.reverse()
      |> Enum.group_by(& &1.uid)
      |> Enum.map(fn {uid, entries} -> {:create, uid, entries} end)

    rehydrates =
      identity_purged
      |> Enum.reverse()
      |> Enum.group_by(fn {_entry, device} -> device.uid end)
      |> Enum.map(fn {uid, pairs} -> {:rehydrate, uid, pairs} end)

    successors =
      succeed
      |> Enum.reverse()
      |> Enum.group_by(fn {_entry, root, _next, _head, _action, _pins} -> root.uid end)
      |> Enum.map(fn {uid, group} -> {:succeed, uid, group} end)

    creates ++ rehydrates ++ successors
  end

  defp commit_identity_work(items, parent_ips, context, observed_at, actor) do
    by_id = Map.new(items, &{work_id(&1), &1})
    owners = work_owner_index(items)

    parents =
      Map.new(items, fn item ->
        {work_id(item), work_parent_id(item, parent_ips, owners)}
      end)

    ordered = Enum.map(topo_uids(Map.keys(by_id), parents), &Map.fetch!(by_id, &1))

    {chunks, context, batch, _pending} =
      Enum.reduce(ordered, {[], context, [], MapSet.new()}, fn item, acc ->
        {chunks, context, batch, pending} = acc

        if batch == [] or batchable_work?(item, hd(batch), parents, pending) do
          {chunks, context, [item | batch], MapSet.put(pending, work_id(item))}
        else
          {added, context} =
            flush_identity_work(Enum.reverse(batch), parent_ips, context, observed_at, actor)

          {[added | chunks], context, [item], MapSet.new([work_id(item)])}
        end
      end)

    {added, context} =
      flush_identity_work(Enum.reverse(batch), parent_ips, context, observed_at, actor)

    {Enum.concat(Enum.reverse([added | chunks])), context}
  end

  defp batchable_work?(item, current, parents, pending) do
    parent = Map.get(parents, work_id(item))

    work_kind(item) == work_kind(current) and work_kind(item) != :succeed and
      (is_nil(parent) or not MapSet.member?(pending, parent))
  end

  defp flush_identity_work([], _parent_ips, context, _observed_at, _actor), do: {[], context}

  defp flush_identity_work(items, parent_ips, context, observed_at, actor) do
    case hd(items) do
      {:create, _, _} ->
        entries = Enum.flat_map(items, fn {:create, _, entries} -> entries end)
        created = create_polled_devices(entries, parent_ips, context, observed_at, actor)
        {created, merge_identity_context(context, created)}

      {:rehydrate, _, _} ->
        pairs = Enum.flat_map(items, fn {:rehydrate, _, pairs} -> pairs end)
        rehydrated = rehydrate_purged_devices(pairs, parent_ips, context, observed_at, actor)
        {rehydrated, merge_identity_context(context, rehydrated)}

      {:succeed, _, group} ->
        [{_entry, root, next, head, action, pins} | _] = group
        entries = Enum.map(group, fn {entry, _, _, _, _, _} -> entry end)

        created =
          commit_identity_successor(
            entries,
            root,
            next,
            head,
            action,
            pins,
            parent_ips,
            context,
            observed_at
          )

        {created, merge_identity_context(context, created)}
    end
  end

  defp merge_identity_context(context, entries),
    do: Map.merge(context, Map.new(entries, &{&1.device_ip, &1.uid}))

  defp work_id({kind, uid, _payload}), do: {kind, uid}
  defp work_kind({kind, _uid, _payload}), do: kind

  defp work_ips({:create, _uid, entries}), do: Enum.map(entries, & &1.device_ip)

  defp work_ips({:rehydrate, _uid, pairs}),
    do: Enum.map(pairs, fn {entry, _device} -> entry.device_ip end)

  defp work_ips({:succeed, _uid, group}),
    do: Enum.map(group, fn {entry, _, _, _, _, _} -> entry.device_ip end)

  defp work_owner_index(items) do
    Enum.reduce(items, %{}, fn item, acc ->
      Enum.reduce(work_ips(item), acc, fn ip, acc -> Map.put_new(acc, ip, work_id(item)) end)
    end)
  end

  defp work_parent_id(item, parent_ips, owners) do
    self_id = work_id(item)
    owner = Map.get(owners, Map.get(parent_ips, hd(work_ips(item))))

    if is_nil(owner) or owner == self_id, do: nil, else: owner
  end

  defp topo_uids(uids, parents) do
    do_topo(MapSet.new(uids), parents, [])
  end

  defp do_topo(pending, parents, acc) do
    ready =
      pending
      |> Enum.filter(fn uid ->
        parent = Map.get(parents, uid)
        is_nil(parent) or not MapSet.member?(pending, parent)
      end)
      |> Enum.sort()

    case ready do
      [] ->
        Enum.reverse(acc, Enum.sort(pending))

      _ ->
        do_topo(MapSet.difference(pending, MapSet.new(ready)), parents, Enum.reverse(ready, acc))
    end
  end

  defp commit_identity_successor(
         entries,
         root,
         next,
         head,
         action,
         pins,
         parent_ips,
         context,
         observed_at
       ) do
    case Fence.fenced_write(pins, :mapper_successor, fn stale ->
           if MapSet.size(stale) == 0 do
             with :ok <- reject_reused_successor(root, next),
                  :ok <- confirm_successor_selection(root, next, head, action),
                  :ok <- advance_identity_successor(root, next, head) do
               case action do
                 :progress ->
                   {:ok, :progress}

                 :create ->
                   write_successor_devices(
                     entries,
                     next,
                     root,
                     parent_ips,
                     context,
                     observed_at
                   )
               end
             end
           else
             {:ok, :withheld}
           end
         end) do
      {:ok, {:progress, _stale}} ->
        Logger.warning(
          "Mapper deferred a successor for #{root.uid} after " <>
            "#{@identity_successor_reads} identities"
        )

        []

      {:ok, {:withheld, _stale}} ->
        []

      {:ok, {batch, _stale}} ->
        publish_polled_devices(batch)
        remap_polled_entries(Enum.map(entries, &%{&1 | uid: next}), batch.remap)

      {:error, reason} ->
        Logger.warning(
          "Mapper purged identity successor for #{root.uid} rolled back: #{inspect(reason)}"
        )

        []
    end
  end

  defp reject_reused_successor(root, next) when next == root.uid, do: {:error, :successor_reused}
  defp reject_reused_successor(_root, _next), do: :ok

  defp confirm_successor_selection(root, next, head, action) do
    chain = successor_chain(root, head)

    rows =
      [root.uid | chain]
      |> Enum.uniq()
      |> then(fn uids -> Repo.all(from(d in Device, where: d.uid in ^uids)) end)
      |> Map.new(&{&1.uid, &1})

    case choose_successor(chain, rows) do
      {_examined, {^action, ^next}} ->
        if successor_root_current?(Map.get(rows, root.uid), root, head),
          do: :ok,
          else: {:error, :successor_selection_changed}

      _ ->
        {:error, :successor_selection_changed}
    end
  end

  defp successor_root_current?(%Device{} = row, root, head) do
    row.identity_revision == root.identity_revision and not is_nil(row.deleted_at) and
      not is_nil(row.identity_purged_at) and metadata_successor(row) == head and
      row.deleted_reason != "merged" and not Device.retained_reason?(row.deleted_reason)
  end

  defp successor_root_current?(_row, _root, _head), do: false

  defp write_successor_devices(entries, next, root, parent_ips, context, observed_at) do
    allowed = provisional_successor_target(entries, next)

    case write_polled_device_rows(
           Enum.map(entries, &%{&1 | uid: next}),
           parent_ips,
           context,
           observed_at
         ) do
      {:ok, %{remap: remap} = batch} ->
        adopted = Map.get(remap, next, next)

        with :ok <- accept_successor_publication(next, adopted, allowed, root),
             :ok <- record_adopted_successor(root, next, adopted) do
          {:ok, batch}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp provisional_successor_target(entries, next) do
    %{device_ip: ip, partition: partition} = hd(entries)

    DeviceWrites.adoptable_provisional_seed_uid(ip, partition, next) || next
  end

  defp accept_successor_publication(next, adopted, allowed, root) do
    cond do
      adopted != next and adopted != allowed ->
        {:error, :successor_not_published}

      not successor_tombstone_intact?(root.uid) ->
        {:error, :successor_not_published}

      adopted == next ->
        if successor_live_mapper?(next), do: :ok, else: {:error, :successor_not_published}

      live_adopted_successor?(adopted) ->
        :ok

      true ->
        {:error, :successor_not_published}
    end
  end

  defp live_adopted_successor?(uid) do
    case Repo.one(
           from(d in Device,
             where: d.uid == ^uid,
             lock: "FOR NO KEY UPDATE",
             select: %{
               deleted_at: d.deleted_at,
               identity_purged_at: d.identity_purged_at,
               source_retired_at: d.source_retired_at,
               deleted_reason: d.deleted_reason,
               discovery_sources: d.discovery_sources
             }
           )
         ) do
      %{
        deleted_at: nil,
        identity_purged_at: nil,
        source_retired_at: nil,
        deleted_reason: reason,
        discovery_sources: sources
      } ->
        reason != "merged" and not Device.retained_reason?(reason) and is_list(sources) and
          "mapper" in sources

      _ ->
        false
    end
  end

  defp record_adopted_successor(_root, next, next), do: :ok

  defp record_adopted_successor(root, next, adopted) do
    case Repo.query(
           """
           UPDATE platform.ocsf_devices
           SET metadata = jsonb_set(
                 COALESCE(metadata, '{}'::jsonb),
                 '{_seed_successor}',
                 to_jsonb($2::text),
                 true
               )
           WHERE uid = $1 AND identity_revision = $3
             AND metadata->>'_seed_successor' = $4
             AND deleted_at IS NOT NULL
             AND identity_purged_at IS NOT NULL
             AND COALESCE(deleted_reason, '') <> ALL($5::text[])
           """,
           [root.uid, adopted, root.identity_revision + 1, next, unsucceeded_reasons()]
         ) do
      {:ok, %{num_rows: 1}} -> :ok
      {:ok, %{num_rows: 0}} -> {:error, :successor_not_published}
      {:error, reason} -> {:error, reason}
    end
  end

  defp successor_live_mapper?(uid) do
    Repo.exists?(
      from(d in Device,
        where: d.uid == ^uid and is_nil(d.deleted_at) and "mapper" in d.discovery_sources
      )
    )
  end

  defp advance_identity_successor(root, next, head) do
    case Repo.query(
           """
           UPDATE platform.ocsf_devices
           SET metadata = jsonb_set(
                 COALESCE(metadata, '{}'::jsonb),
                 '{_seed_successor}',
                 to_jsonb($2::text),
                 true
               ),
               identity_revision = identity_revision + 1
           WHERE uid = $1 AND identity_revision = $3
             AND metadata->>'_seed_successor' IS NOT DISTINCT FROM $4::text
             AND deleted_at IS NOT NULL
             AND identity_purged_at IS NOT NULL
             AND COALESCE(deleted_reason, '') <> ALL($5::text[])
           """,
           [root.uid, next, root.identity_revision, head, unsucceeded_reasons()]
         ) do
      {:ok, %{num_rows: 1}} -> :ok
      {:ok, %{num_rows: 0}} -> {:error, :identity_fence_stale}
      {:error, reason} -> {:error, reason}
    end
  end

  # Deletions after which a polled address gets no successor record.
  defp unsucceeded_reasons, do: ["merged" | Device.retained_reasons()]

  defp successor_tombstone_intact?(uid) do
    Repo.exists?(
      from(d in Device,
        where: d.uid == ^uid and not is_nil(d.deleted_at) and not is_nil(d.identity_purged_at)
      )
    )
  end

  defp leave_deleted(%Device{} = device) do
    Logger.info(
      "Mapper left device #{device.uid} deleted (reason #{inspect(device.deleted_reason)}, " <>
        "by #{inspect(device.deleted_by)}); its polls are not attached"
    )

    {:skip, device.uid}
  end

  defp rehydrate_purged_devices([], _parent_ips, _context, _observed_at, _actor), do: []

  defp rehydrate_purged_devices(purged, parent_ips, context, observed_at, actor) do
    groups = Enum.group_by(purged, fn {_entry, device} -> device.uid end)

    purged
    |> Enum.uniq_by(fn {_entry, device} -> device.uid end)
    |> Enum.flat_map(fn {entry, device} ->
      case rehydrate_purged_device(entry, device, parent_ips, context, observed_at, actor) do
        {:ok, batch} ->
          publish_polled_devices(batch)

          groups
          |> Map.fetch!(device.uid)
          |> Enum.map(fn {group_entry, _device} -> group_entry end)
          |> remap_polled_entries(batch.remap)

        :error ->
          []
      end
    end)
  end

  defp rehydrate_purged_device(entry, device, parent_ips, context, observed_at, actor) do
    rehydrate = fn ->
      case restore_polled_device(device, actor) do
        {:restored, _restored, true} -> :ok
        _ -> Repo.rollback(:restore_failed)
      end

      if strong_entry?(entry), do: stamp_identity_observed([device.uid], observed_at)

      case write_polled_device_rows([entry], parent_ips, context, observed_at) do
        {:ok, %{remap: remap} = batch} ->
          if purged_refill_kept?([device.uid], remap),
            do: batch,
            else: Repo.rollback(:refill_failed)

        {:error, reason} ->
          Repo.rollback(reason)
      end
    end

    # The restore and the device write queue their hints until this transaction commits.
    case NotificationQueue.with_queue(fn -> Repo.transaction(rehydrate) end) do
      {:ok, batch} ->
        {:ok, batch}

      {:error, reason} ->
        Logger.warning(
          "Mapper purged identity rehydration for #{device.uid} rolled back: #{inspect(reason)}"
        )

        :error
    end
  end

  # A new device is written through the same strong-identifier device write the sync path uses
  # (`DeviceWrites.bulk_upsert_devices/3`), so the address it was polled at is claimed with the
  # same rules as any other strong write: an anchorless provisional seed holding the address is
  # adopted, and any other live holder is left in place with the conflict recorded.
  defp create_polled_devices([], _parent_ips, _context, _observed_at, _actor), do: []

  defp create_polled_devices(new, parent_ips, context, observed_at, _actor) do
    case write_polled_device_rows(new, parent_ips, context, observed_at) do
      {:ok, batch} ->
        publish_polled_devices(batch)
        remap_polled_entries(new, batch.remap)

      {:error, reason} ->
        Logger.warning("Failed to write mapper-discovered devices: #{inspect(reason)}")
        []
    end
  end

  defp write_polled_device_rows(entries, parent_ips, context, observed_at) do
    representatives = Enum.uniq_by(entries, & &1.uid)
    timestamp = DateTime.truncate(observed_at, :second)
    resolved_updates = Enum.map(representatives, &{new_device_update(&1), &1.uid})

    strong_uids =
      for entry <- representatives, strong_entry?(entry), into: MapSet.new(), do: entry.uid

    # A MAC poll observed each device itself (stamp_identity_observed/2); weak
    # address or sighting evidence does not.
    device_records =
      resolved_updates
      |> DeviceRecords.build_device_upsert_records(timestamp)
      |> Enum.map(fn record ->
        record
        |> maybe_put(
          :identity_observed_at,
          if(MapSet.member?(strong_uids, record.uid), do: observed_at)
        )
        |> put_mapper_management_device(
          find_management_device_uid(record.ip, parent_ips, context)
        )
      end)

    previous_states = StateEvents.previous_device_states(device_records)

    case DeviceWrites.bulk_upsert_devices(device_records, strong_uids, resolved_updates) do
      {:ok, remap} ->
        {:ok, %{records: device_records, previous: previous_states, remap: remap}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp publish_polled_devices(%{records: device_records, previous: previous_states, remap: remap}) do
    device_records
    |> Stream.map(&Map.get(remap, &1.uid, &1.uid))
    |> DevicePubSub.broadcast_invalidated()

    StateEvents.publish_device_state_transitions(device_records, previous_states, remap)
    StateEvents.invalidate_identity_cache_for_device_records(device_records)
    _ = DeviceWrites.maybe_refresh_inventory_rollups(:ok, length(device_records))
  end

  defp remap_polled_entries(entries, remap) do
    Enum.map(entries, fn entry ->
      uid = Map.get(remap, entry.uid, entry.uid)
      Logger.info("Mapper wrote device #{uid} for IP #{entry.device_ip}")
      %{entry | uid: uid}
    end)
  end

  defp new_device_update(%{device_ip: device_ip, partition: partition, macs: macs} = entry) do
    Normalize.normalize_update(%{
      "ip" => device_ip,
      "mac" => List.first(macs),
      "partition" => partition,
      "source" => "mapper",
      "metadata" =>
        Map.get(entry, :metadata, %{
          "identity_state" => "provisional",
          "identity_source" => "mapper_primary_mac_seed"
        })
    })
  end

  defp strong_entry?(entry), do: Map.get(entry, :strong, true)

  # An existing device keeps its address while that address is still one of its own: the
  # address it was polled at, or one its interfaces report (a router polled at its WAN and
  # LAN addresses is one device, and must not flip between them). A recorded address the
  # device no longer reports moves to the address it was polled at only through the shared
  # keep decision (`DeviceWrites.direct_write_takes_primary?/3`), and the move records the
  # mapper as its source, so another source's equally strong address is not displaced.
  defp maybe_move_device_address(polled, %Device{} = device, records, observed_at, actor) do
    current = normalize_alias_ip(device.ip)

    if current in own_addresses(polled.device_ip, records) or
         not valid_alias_ip?(polled.device_ip) or
         not DeviceWrites.direct_write_takes_primary?(device, polled.device_ip, @mapper_ip_source) do
      :ok
    else
      move_device_address(device, polled.device_ip, polled.partition, observed_at, actor)
    end
  end

  defp own_addresses(device_ip, records) do
    records
    |> Enum.filter(&(&1.device_ip == device_ip))
    |> Enum.flat_map(&List.wrap(&1.ip_addresses))
    |> Enum.map(&bare_address/1)
    |> Enum.concat([device_ip])
    |> Enum.reject(&is_nil/1)
  end

  defp bare_address(value) when is_binary(value) do
    value |> String.split("/", parts: 2) |> hd() |> String.trim()
  end

  defp bare_address(_value), do: nil

  # Moves an existing device to the address it was polled at, under the newer-observation rule
  # of `DeviceWrites.claim_address_from_holder/5`: the address follows the newer
  # identity-bearing observation (`DeviceWrites.observed_after?/2`). A live holder whose last
  # one is before this poll, or that has none, is stale (DHCP churn), so it releases the
  # address in the same transaction the device takes it in. A holder not older keeps it, the
  # device keeps its own address, and the refusal is recorded as an active-IP conflict.
  defp move_device_address(%Device{} = device, ip, partition, observed_at, actor) do
    case live_address_holder(ip, partition, device.uid) do
      nil ->
        case set_device_address(device, ip, actor) do
          {:ok, _device} ->
            Logger.info("Mapper moved device #{device.uid} to polled address #{ip}")

          {:error, reason} ->
            log_move_failure(device, ip, reason)
        end

      %{uid: holder_uid} = holder ->
        if DeviceWrites.observed_after?(%{identity_observed_at: observed_at}, holder) do
          take_address_from_stale_holder(device, holder_uid, ip, actor)
        else
          Logger.info(
            "Mapper left polled address #{ip} with #{holder_uid}; device #{device.uid} keeps " <>
              "#{inspect(device.ip)}"
          )

          record_address_conflict(device, holder_uid, ip, :drop_ip)
        end
    end
  end

  defp take_address_from_stale_holder(%Device{} = device, holder_uid, ip, actor) do
    # The release queues its holder's hint until this transaction commits.
    result =
      NotificationQueue.with_queue(fn ->
        Repo.transaction(fn ->
          # A stale release: an anchorless sweep seed that releases its only address is
          # soft-deleted as seed_released in this transaction.
          DeviceWrites.lock_and_clear_for_upsert([%{uid: device.uid}], [], [{holder_uid, ip}])

          case set_device_address(device, ip, actor, return_notifications?: true) do
            {:ok, _device, notifications} -> notifications
            {:error, reason} -> Repo.rollback(reason)
          end
        end)
      end)

    case result do
      {:ok, notifications} ->
        Ash.Notifier.notify(notifications)

        Logger.info(
          "Mapper moved device #{device.uid} to polled address #{ip}, released from stale " <>
            "holder #{holder_uid}"
        )

        record_address_conflict(device, holder_uid, ip, :release_holder)

      {:error, reason} ->
        log_move_failure(device, ip, reason)
    end
  end

  defp set_device_address(%Device{} = device, ip, actor, opts \\ []) do
    device
    |> Ash.Changeset.for_update(:update, %{
      ip: ip,
      ip_source: @mapper_ip_source,
      ip_seen_at: DateTime.utc_now()
    })
    |> Ash.update(Keyword.put(opts, :actor, actor))
  end

  defp log_move_failure(%Device{} = device, ip, reason) do
    Logger.warning("Mapper could not move device #{device.uid} to #{ip}: #{inspect(reason)}")
  end

  defp record_address_conflict(%Device{} = device, holder_uid, ip, action) do
    conflict =
      SourceIdentityDrift.build_active_ip_conflict(
        %{uid: device.uid, mac: device.mac, metadata: %{"integration_type" => "mapper"}},
        holder_uid,
        ip,
        action: action
      )

    SourceIdentityDrift.record_conflicts([conflict])

    DecisionLog.record(:ip_conflict, "active_ip_conflict", [device.uid, holder_uid],
      subject: ip,
      source: "mapper",
      evidence: %{
        "incoming_device_uid" => device.uid,
        "existing_device_uid" => holder_uid,
        "ip" => ip,
        "proposed_action" => conflict.proposed_action
      }
    )
  end

  defp live_address_holder(ip, partition, device_uid) do
    Repo.one(
      from(d in Device,
        where: d.ip == ^ip and d.partition == ^normalize_partition(partition),
        where: is_nil(d.deleted_at) and d.uid != ^device_uid,
        select: %{uid: d.uid, identity_observed_at: d.identity_observed_at},
        limit: 1
      )
    )
  end

  # Registers the polled MACs no record holds yet. A MAC already held stays with its holder:
  # ownership moves only through an audited merge, and the Resolver has already put every
  # holder of these MACs through the merge policy.
  defp register_unowned_macs(%{macs: macs, partition: partition} = polled, actor) do
    owned = macs |> mac_owner_rows(partition) |> MapSet.new(fn {mac, _uid} -> mac end)
    unowned = Enum.reject(macs, &MapSet.member?(owned, &1))

    register_mapper_mac_identifiers(
      polled.uid,
      unowned,
      polled.device_ip,
      partition,
      actor,
      :sync
    )
  end

  # All mapper device creation routes through DIRE: the reconciler decides the
  # UID by consulting strong identifiers, confirmed IP aliases, and the
  # merge-audit canonical mapping (so merged-away devices are never
  # resurrected) before falling back to the deterministic `sr:` uid. The
  # update never carries the polling agent's identity. `preferred_device_id`
  # is a tie-break among records the MACs identify, never an identity.
  defp resolve_device_uid_via_dire(ip, partition, mac_evidence, actor, preferred_device_id \\ nil) do
    update = %{
      device_id: preferred_device_id,
      ip: ip,
      mac: List.first(mac_evidence),
      mac_addresses: mac_evidence,
      partition: partition,
      metadata: %{}
    }

    case IdentityReconciler.resolve_device_id(update, actor: actor) do
      {:ok, uid} when is_binary(uid) and uid != "" ->
        {:ok, uid}

      {:ok, other} ->
        {:error, {:unresolved_device_uid, other}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Register the mapper's interface MAC evidence for the resolved device
  # through DIRE so subsequent updates carrying any of these MACs resolve to
  # the same device. Confidence is derived per-MAC (IEEE local bit) inside the
  # reconciler. The polling agent's `agent_id` is never registered for the
  # polled device (Polling Agent Exclusion).
  defp register_mapper_mac_identifiers(_device_uid, [], _ip, _partition, _actor, _mode), do: :ok

  defp register_mapper_mac_identifiers(device_uid, macs, ip, partition, actor, mode) do
    ids =
      IdentityReconciler.extract_strong_identifiers(%{
        device_id: nil,
        ip: ip,
        mac: List.first(macs),
        mac_addresses: macs,
        partition: partition,
        metadata: %{}
      })

    result =
      case mode do
        :sync ->
          Registrar.register_identifiers(device_uid, ids, actor: actor)

        :defer ->
          {result, deferred} =
            Registrar.register_identifiers_deferring_merge(device_uid, ids,
              actor: actor,
              require_same_device?: true
            )

          if result == :ok and deferred != [] do
            NotificationQueue.after_commit(fn ->
              Registrar.run_deferred_merge(deferred, actor)
            end)
          end

          result
      end

    case result do
      :ok ->
        :ok

      {:error, _} = error when mode == :defer ->
        error

      {:error, reason} ->
        Logger.warning(
          "Mapper identifier registration failed for #{device_uid}: #{inspect(reason)}"
        )

        :ok
    end
  rescue
    e ->
      Logger.warning("Mapper identifier registration raised for #{device_uid}: #{inspect(e)}")
      if mode == :defer, do: {:error, {:identifier_registration_failed, e}}, else: :ok
  end

  @doc false
  def find_device_uid_by_alias(device_ip, partition, actor) do
    if AliasPolicy.valid_alias_ip?(device_ip) do
      do_find_device_uid_by_alias(device_ip, partition, actor)
    else
      {:ok, nil}
    end
  end

  defp do_find_device_uid_by_alias(device_ip, partition, actor) do
    case DeviceAliasState.lookup_by_value(:ip, device_ip, actor: actor) do
      {:ok, aliases} ->
        {:ok, select_alias_device_uid(aliases, partition, &live_alias_holder?(&1, actor), actor)}

      {:error, reason} ->
        Logger.warning(
          "Failed alias lookup for mapper-discovered IP #{device_ip}: #{inspect(reason)}"
        )

        {:error, reason}
    end
  rescue
    e ->
      Logger.warning("Alias lookup raised for mapper-discovered IP #{device_ip}: #{inspect(e)}")
      {:error, e}
  end

  defp eligible_alias_partition?(alias_partition, requested_partition) do
    alias_partition = normalize_partition(alias_partition)
    requested_partition = normalize_partition(requested_partition)
    alias_partition == requested_partition
  end

  # A failed stale-alias recheck invalidates the lookup. Do not fall
  # through to a lower-ranked holder from the same snapshot.
  defp select_alias_device_uid(aliases, partition, live?, actor) do
    case ranked_alias(aliases, partition, live?) do
      nil -> nil
      row -> maybe_reactivate_alias(row, actor)
    end
  end

  defp ranked_alias(aliases, partition, live?) do
    aliases
    |> Enum.filter(&eligible_alias_partition?(&1.partition, partition))
    |> Enum.reject(&(&1.state in [:replaced, :archived]))
    |> Enum.reject(&match?(%{state: :stale, metadata: %{"stale_reason" => "superseded"}}, &1))
    |> Enum.sort_by(& &1.device_id)
    |> Enum.sort_by(&alias_rank_key/1, :desc)
    |> Enum.find(live?)
  end

  defp live_alias_holder?(alias_state, actor) do
    match?(
      {:ok, %Device{deleted_at: nil}},
      Device.get_by_uid(alias_state.device_id, false, actor: actor)
    )
  end

  # Every IP alias row for the given addresses, and which of the devices they
  # name are live, in one query per chunk each. Feeds resolve_alias_device_uid/4,
  # which applies find_device_uid_by_alias/3's selection to one address.
  defp alias_rows_by_ip([], _actor), do: {:ok, %{by_ip: %{}, live: MapSet.new()}}

  defp alias_rows_by_ip(ips, actor) do
    rows =
      ips
      |> Enum.filter(&AliasPolicy.valid_alias_ip?/1)
      |> Enum.chunk_every(@batch_lookup_chunk_size)
      |> Enum.flat_map(fn chunk ->
        DeviceAliasState
        |> Ash.Query.filter(alias_type == :ip and alias_value in ^chunk)
        |> Ash.read!(actor: actor)
      end)

    live =
      rows
      |> Enum.map(& &1.device_id)
      |> Enum.uniq()
      |> Enum.chunk_every(@batch_lookup_chunk_size)
      |> Enum.flat_map(fn chunk ->
        Repo.all(
          from(d in Device, where: is_nil(d.deleted_at) and d.uid in ^chunk, select: d.uid)
        )
      end)
      |> MapSet.new()

    {:ok, %{by_ip: Enum.group_by(rows, & &1.alias_value), live: live}}
  rescue
    e ->
      Logger.warning("Alias lookup raised for mapper candidate IPs: #{inspect(e)}")
      {:error, e}
  end

  defp resolve_alias_device_uid(ip, partition, alias_rows, actor) do
    cond do
      not AliasPolicy.valid_alias_ip?(ip) ->
        {:ok, nil}

      match?({:error, _}, alias_rows) ->
        find_device_uid_by_alias(ip, partition, actor)

      true ->
        {:ok, %{by_ip: by_ip, live: live}} = alias_rows
        aliases = Map.get(by_ip, ip, [])

        {:ok,
         select_alias_device_uid(aliases, partition, &MapSet.member?(live, &1.device_id), actor)}
    end
  end

  defp normalize_partition(nil), do: "default"
  defp normalize_partition(""), do: "default"
  defp normalize_partition(value), do: value

  # Alias rows are per device, so the address's rows rank as DeviceAliasState.holder_sort/0
  # orders them within a state: most recently seen first, then most sightings, then (by the
  # stable sort after a device_id sort) lowest device id.
  defp alias_rank_key(alias_state) do
    state_rank =
      case alias_state.state do
        :confirmed -> 4
        :updated -> 3
        :detected -> 2
        :stale -> 1
        _ -> 0
      end

    sighting_count = alias_state.sighting_count || 0

    last_seen_unix =
      case alias_state.last_seen_at do
        %DateTime{} = dt -> DateTime.to_unix(dt, :microsecond)
        _ -> 0
      end

    {state_rank, last_seen_unix, sighting_count}
  end

  defp maybe_reactivate_alias(
         %DeviceAliasState{state: :stale, alias_value: value, device_id: device_id} = alias_state,
         actor
       ) do
    pins = Fence.pin_batch([device_id])
    {pins, _retained} = Fence.take_retained(pins, :mapper_alias_reactivate)
    {pins, _absent} = take_absent_pins(pins, :mapper_alias_reactivate)

    with true <- AliasPolicy.valid_alias_ip?(value) and is_integer(pins[device_id]),
         {:ok, {%DeviceAliasState{}, _}} <-
           Fence.fenced_write(pins, :mapper_alias_reactivate, fn stale ->
             if MapSet.member?(stale, device_id) do
               {:ok, :stale}
             else
               reactivate_live_alias(alias_state, actor)
             end
           end) do
      device_id
    else
      _ -> nil
    end
  rescue
    e ->
      Logger.warning("Failed to reactivate stale alias #{alias_state.id}: #{inspect(e)}")
      nil
  end

  defp maybe_reactivate_alias(alias_state, _actor), do: alias_state.device_id

  defp reactivate_live_alias(
         %{id: id, partition: partition, alias_value: ip, device_id: uid},
         actor
       ) do
    with {:ok, aliases} <- DeviceAliasState.lookup_by_value(:ip, ip, actor: actor),
         %DeviceAliasState{id: ^id, device_id: ^uid, state: :stale} = current <-
           ranked_alias(aliases, partition, &live_alias_holder?(&1, actor)),
         holders = Map.get(address_owners([ip]), {normalize_partition(partition), ip}, %{}),
         false <- Enum.any?(holders, fn {owner, state} -> owner != uid and state == :current end) do
      current
      |> Ash.Changeset.for_update(:reactivate, %{})
      |> Ash.update(actor: actor)
    else
      _ -> {:ok, :skipped}
    end
  end

  defp partition_for_device_ip(device_ip, records) do
    records
    |> Enum.find(fn record -> record.device_ip == device_ip end)
    |> case do
      nil -> "default"
      record -> normalize_partition(record.partition)
    end
  end

  defp management_parent_ips(records) do
    Enum.reduce(records, %{}, fn record, acc ->
      addresses = if is_list(record.ip_addresses), do: record.ip_addresses, else: []

      Enum.reduce(addresses, acc, fn address, acc ->
        case parent_child_ip(address, record.device_ip) do
          nil -> acc
          child -> Map.put_new(acc, child, record.device_ip)
        end
      end)
    end)
  end

  defp parent_child_ip(address, parent_ip) when is_binary(address) do
    child =
      case String.split(address, "/", parts: 2) do
        [ip, _cidr] -> ip
        [ip] -> ip
      end

    if child != parent_ip and ip_matches?(address, child), do: child
  end

  defp parent_child_ip(_address, _parent_ip), do: nil

  # Checks if device_ip appears in any interface's ip_addresses belonging to a
  # different device, and returns that parent device's UID if found.
  defp find_management_device_uid(device_ip, parent_ips, ip_to_uid) do
    case Map.get(parent_ips, device_ip) do
      nil -> nil
      parent_ip -> Map.get(ip_to_uid, parent_ip)
    end
  end

  defp publish_deferred_management(entries, parent_ips, context) do
    # Identity writes and UID remaps have committed. An upsert's proposed parent
    # need not be the persisted parent, so repair and publish from stored rows.
    uids = entries |> Enum.map(& &1.uid) |> Enum.uniq()

    devices =
      Device
      |> where([device], device.uid in ^uids and is_nil(device.deleted_at))
      |> select(
        [device],
        {device.uid, %{uid: device.uid, management_device_id: device.management_device_id}}
      )
      |> Repo.all()
      |> Map.new()

    candidates =
      Enum.flat_map(entries, fn entry ->
        case Map.fetch(devices, entry.uid) do
          {:ok, device} -> [{entry, device}]
          :error -> []
        end
      end)

    live_parents = live_management_parent_uids(candidates)

    pairs =
      Enum.flat_map(candidates, fn {entry, device} ->
        deferred_management_pair(entry, device, parent_ips, context, live_parents)
      end)

    update_management_links(pairs)
    publish_stored_management_links(uids)
  end

  defp publish_stored_management_links(uids) do
    Device
    |> where([child], child.uid in ^uids and is_nil(child.deleted_at))
    |> join(:inner, [child], parent in Device,
      on: parent.uid == child.management_device_id and is_nil(parent.deleted_at)
    )
    |> select([child, parent], {child.uid, parent.uid})
    |> Repo.all()
    |> Enum.each(fn {child, parent} -> TopologyGraph.upsert_managed_by(child, parent) end)
  end

  defp live_management_parent_uids(candidates) do
    uids =
      candidates
      |> Enum.map(fn {_entry, device} -> device.management_device_id end)
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()

    if uids == [] do
      MapSet.new()
    else
      Device
      |> where([device], device.uid in ^uids and is_nil(device.deleted_at))
      |> select([device], device.uid)
      |> Repo.all()
      |> MapSet.new()
    end
  end

  defp deferred_management_pair(entry, device, parent_ips, context, live_parents) do
    parent = find_management_device_uid(entry.device_ip, parent_ips, context)
    stored = device.management_device_id
    stored_live? = is_binary(stored) and MapSet.member?(live_parents, stored)

    if is_binary(parent) and parent != device.uid and parent != stored and not stored_live? do
      [{device.uid, parent}]
    else
      []
    end
  end

  # The mapper's management parent is the weakest management_device_id tier
  # (AttributeStrength): it is recorded with its source so a platform
  # inventory's value -- including a camera inventory's clear to none -- stays.
  defp put_mapper_management_device(attrs, nil), do: attrs

  defp put_mapper_management_device(attrs, parent_uid) do
    attrs
    |> Map.put(:management_device_id, parent_uid)
    |> Map.update(
      :attribute_provenance,
      %{"management_device_id" => mapper_management_tag()},
      &Map.put(&1 || %{}, "management_device_id", mapper_management_tag())
    )
  end

  defp mapper_management_tag, do: AttributeStrength.tag("management_device_id", :mapper, "mapper")

  defp update_management_links([]), do: :ok

  # Fills an empty management parent. A stored parent that names a deleted or
  # missing device counts as empty, so even this weakest tier may fill it when no
  # strength is recorded; a live parent is a populated value. A parent a platform
  # inventory recorded, or cleared, outranks the mapper and is left alone.
  defp update_management_links(pairs) do
    {children, parents} = Enum.unzip(Enum.uniq(pairs))
    tag = %{"management_device_id" => mapper_management_tag()}

    Repo.query!(
      """
      UPDATE platform.ocsf_devices AS child
      SET management_device_id = desired.parent_uid,
          attribute_provenance = COALESCE(child.attribute_provenance, '{}'::jsonb) || $3::jsonb,
          modified_time = timezone('utc', now())
      FROM unnest($1::text[], $2::text[]) AS desired(child_uid, parent_uid)
      JOIN platform.ocsf_devices AS parent
        ON parent.uid = desired.parent_uid AND parent.deleted_at IS NULL
      WHERE child.uid = desired.child_uid
        AND child.deleted_at IS NULL
        AND child.uid <> desired.parent_uid
        AND child.management_device_id IS DISTINCT FROM desired.parent_uid
        AND (
          child.management_device_id IS NULL
          OR NOT EXISTS (
            SELECT 1
            FROM platform.ocsf_devices AS stored_parent
            WHERE stored_parent.uid = child.management_device_id
              AND stored_parent.deleted_at IS NULL
          )
        )
        AND platform.sr_attribute_write_accepted(
          child.attribute_provenance, $3::jsonb, 'management_device_id',
          EXISTS (
            SELECT 1
            FROM platform.ocsf_devices AS live_parent
            WHERE live_parent.uid = child.management_device_id
              AND live_parent.deleted_at IS NULL
          )
        )
      """,
      [children, parents, tag]
    )

    :ok
  end

  # Matches an interface IP (which may include a CIDR suffix like "203.0.113.5/24")
  # against a bare IP address.
  defp ip_matches?(interface_ip, device_ip) when is_binary(interface_ip) do
    interface_ip == device_ip || String.starts_with?(interface_ip, device_ip <> "/")
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp recover_existing_device_uid(device_uid, device_ip, partition, errors, actor) do
    # Device may have been created concurrently; recover by re-reading by IP.
    if Enum.any?(errors, &recoverable_device_create_conflict?/1) do
      recover_existing_device_uid_from_conflict(device_uid, device_ip, partition, errors, actor)
    else
      {:error, errors}
    end
  end

  defp recoverable_device_create_conflict?(%Ash.Error.Changes.InvalidChanges{}), do: true

  defp recoverable_device_create_conflict?(%InvalidAttribute{} = error) do
    error.field == :uid and
      Keyword.get(error.private_vars || [], :constraint_type) == :unique
  end

  defp recoverable_device_create_conflict?(_error), do: false

  defp recover_existing_device_uid_from_conflict(device_uid, device_ip, partition, errors, actor) do
    if device_exists?(device_uid, partition, actor) do
      {:ok, device_uid}
    else
      case lookup_device_uids_by_ip([device_ip], partition) do
        %{^device_ip => uid} -> {:ok, uid}
        _ -> {:error, errors}
      end
    end
  end

  defp device_exists?(uid, partition, actor) when is_binary(uid) do
    case Device.get_by_uid(uid, false, actor: actor) do
      {:ok, %Device{partition: ^partition, deleted_at: nil}} -> true
      _ -> false
    end
  rescue
    _ -> false
  end

  # Deterministically ordered MAC evidence for a polled device: physical and
  # aggregate interfaces only (loopback/virtual/bridge/tunnel and VRRP
  # interfaces are not identity evidence), and only globally-unique MACs: a
  # locally administered (randomized or virtual) MAC never identifies a device.
  # The sorted-first entry is the primary identity seed, matching the historical
  # deterministic-uid derivation.
  defp derive_identity_macs(device_ip, records) do
    records
    |> Enum.filter(&(&1.device_ip == device_ip))
    |> Enum.filter(&primary_identity_interface?/1)
    |> Enum.map(& &1.if_phys_address)
    |> Mac.universal_macs()
    |> Enum.sort()
  end

  # The unicast MACs of the records' primary identity interfaces, locally administered ones
  # included: what a poll reports, recorded on a sighting and never used as identity.
  defp reported_interface_macs(records) do
    records
    |> Enum.filter(&primary_identity_interface?/1)
    |> Enum.flat_map(&Mac.normalize_mac_list(&1.if_phys_address))
    |> Enum.reject(&(Mac.reserved_mac_value?(&1) or Mac.multicast_mac?(&1)))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp primary_identity_interface?(record) do
    not vrrp_interface?(record) and
      case String.downcase(to_string(record.interface_kind || "")) do
        "loopback" -> false
        "virtual" -> false
        "bridge" -> false
        "tunnel" -> false
        _ -> true
      end
  end

  defp vrrp_interface?(record) do
    Enum.any?([record.if_name, record.if_descr], &vrrp_interface_label?/1)
  end

  defp vrrp_interface_label?(label) when is_binary(label) do
    label
    |> String.trim()
    |> String.downcase()
    |> String.starts_with?("vrrp")
  end

  defp vrrp_interface_label?(_label), do: false

  defp normalize_mac(nil), do: nil
  defp normalize_mac(mac), do: IdentityReconciler.normalize_mac(mac)

  defp lookup_address_uids(ips, partition) do
    Map.merge(lookup_device_uids_by_ip(ips, partition), registered_ip_uids(ips, partition))
  end

  defp registered_ip_uids(ips, partition) do
    build_identifier_topology_index([], ips, [partition]).ip_to_uid
  end

  defp lookup_device_uids_by_ip([], _partition), do: %{}

  defp lookup_device_uids_by_ip(ips, partition) do
    query =
      from(d in Device,
        where: is_nil(d.deleted_at),
        where: d.ip in ^ips and d.partition == ^partition,
        select: {d.ip, d.uid, d.metadata}
      )

    query
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0))
    |> Map.new(fn {ip, entries} -> {ip, canonical_uid_for_ip_entries(entries)} end)
  rescue
    e ->
      Logger.warning("Device UID lookup failed: #{inspect(e)}")
      %{}
  end

  defp canonical_uid_for_ip_entries(entries) do
    entries
    |> Enum.sort_by(&device_ip_resolution_rank/1)
    |> Enum.find_value(fn
      {_ip, uid, _metadata} -> maybe_canonical_topology_uid(uid)
      _ -> nil
    end)
  end

  defp maybe_canonical_topology_uid(uid) do
    normalized_uid = normalize_string(uid)
    if canonical_topology_uid?(normalized_uid), do: uid
  end

  defp device_ip_resolution_rank({_ip, uid, metadata}) do
    metadata = if is_map(metadata), do: metadata, else: %{}
    identity_source = normalize_string(Map.get(metadata, "identity_source"))
    identity_state = normalize_string(Map.get(metadata, "identity_state"))

    provisional_rank =
      if identity_source == "mapper_topology_sighting" do
        1
      else
        0
      end

    uid_rank =
      if is_binary(uid) and String.starts_with?(uid, "sr:") do
        0
      else
        1
      end

    state_rank =
      case identity_state do
        "canonical" -> 0
        "provisional" -> 1
        _ -> 2
      end

    {provisional_rank, uid_rank, state_rank, uid || ""}
  end

  # Resolve device IDs for topology records (local_device_id and neighbor_device_id)
  defp resolve_topology_device_ids(records) do
    indexes = topology_indexes(records)

    Enum.flat_map(records, fn record ->
      resolve_topology_endpoints([record], indexes[normalize_partition(record.partition)])
    end)
  end

  defp topology_indexes(records) do
    records
    |> Enum.group_by(&normalize_partition(&1.partition))
    |> Map.new(fn {partition, group} -> {partition, build_topology_device_index(group)} end)
  end

  @doc false
  def enrich_resolved_topology_records(records, devices_by_uid \\ nil)

  def enrich_resolved_topology_records([], _devices_by_uid), do: []

  def enrich_resolved_topology_records(records, nil) when is_list(records) do
    enrich_resolved_topology_records(records, topology_enrichment_devices(records))
  end

  def enrich_resolved_topology_records(records, %{
        devices_by_uid: devices_by_uid,
        strong_device_ids: strong_device_ids
      })
      when is_list(records) do
    Enum.map(records, &enrich_resolved_topology_record(&1, devices_by_uid, strong_device_ids))
  end

  def enrich_resolved_topology_records(records, devices_by_uid)
      when is_list(records) and is_map(devices_by_uid) do
    strong_device_ids = strong_topology_device_ids(records)
    Enum.map(records, &enrich_resolved_topology_record(&1, devices_by_uid, strong_device_ids))
  end

  defp topology_enrichment_devices(records) do
    records
    |> Enum.flat_map(&topology_record_device_ids/1)
    |> Enum.uniq()
    |> lookup_topology_devices_by_uid()
    |> Map.new(fn device -> {normalize_string(device.uid), device} end)
  end

  defp enrich_resolved_topology_record(record, devices_by_uid, strong_device_ids)
       when is_map(record) do
    cond do
      snmp_arp_fdb_record?(record) ->
        maybe_promote_snmp_fdb_attachment(record, devices_by_uid, strong_device_ids)

      direct_endpoint_attachment_record?(record) ->
        maybe_promote_direct_endpoint_attachment(record, devices_by_uid)

      true ->
        record
    end
  end

  defp enrich_resolved_topology_record(record, _devices_by_uid, _strong_device_ids), do: record

  defp maybe_promote_snmp_fdb_attachment(record, devices_by_uid, strong_device_ids) do
    neighbor_uid = normalize_string(Map.get(record, :neighbor_device_id))
    neighbor_device = Map.get(devices_by_uid, neighbor_uid)

    cond do
      MapSet.member?(strong_device_ids, neighbor_uid) ->
        ensure_relation_family(record, "INFERRED_TO")

      endpoint_attachment_candidate_device?(neighbor_device) ->
        metadata =
          record
          |> Map.get(:metadata)
          |> ensure_map()
          |> Map.put("evidence_class", "inferred-segment")
          |> Map.put("relation_family", "ATTACHED_TO")
          |> maybe_put_metadata_value("confidence_tier", "medium")
          |> maybe_put_metadata_value("confidence_score", 72)
          |> maybe_put_metadata_value("confidence_reason", "arp_fdb_port_mapping")

        Map.put(record, :metadata, metadata)

      true ->
        ensure_relation_family(record, "INFERRED_TO")
    end
  end

  defp snmp_arp_fdb_record?(record) when is_map(record) do
    normalize_topology_protocol(Map.get(record, :protocol)) == "snmp-l2" and
      metadata_value(Map.get(record, :metadata), "source") == "snmp-arp-fdb"
  end

  defp direct_endpoint_attachment_record?(record) when is_map(record) do
    metadata_value(Map.get(record, :metadata), "source") in ["lldp", "cdp"]
  end

  # LLDP/CDP neighbors that resolved to a provisional endpoint-candidate device
  # get the ATTACHED_TO upgrade; infrastructure-resolved (or unresolved)
  # neighbors keep their direct-physical CONNECTS_TO backbone semantics. The
  # strong-evidence set is deliberately not consulted here: an LLDP/CDP record
  # marks its own neighbor strong, which would make the upgrade unreachable.
  defp maybe_promote_direct_endpoint_attachment(record, devices_by_uid) do
    neighbor_uid = normalize_string(Map.get(record, :neighbor_device_id))
    neighbor_device = Map.get(devices_by_uid, neighbor_uid)

    if endpoint_attachment_candidate_device?(neighbor_device) do
      metadata =
        record
        |> Map.get(:metadata)
        |> ensure_map()
        |> Map.put("relation_family", "ATTACHED_TO")

      Map.put(record, :metadata, metadata)
    else
      record
    end
  end

  defp endpoint_attachment_candidate_device?(device) when is_map(device) do
    metadata = ensure_map(Map.get(device, :metadata))
    type = normalize_string(Map.get(device, :type))
    type_id = Map.get(device, :type_id)
    identity_source = normalize_string(Map.get(metadata, "identity_source"))
    identity_state = normalize_string(Map.get(metadata, "identity_state"))
    device_role = normalize_string(Map.get(metadata, "device_role"))
    name = normalize_string(Map.get(device, :name))
    hostname = normalize_string(Map.get(device, :hostname))

    provisional_topology_sighting? =
      identity_source == "mapper_topology_sighting" or identity_state == "provisional"

    endpoint_like_role? = device_role in [nil, "", "host", "unknown"]

    provisional_topology_sighting? and endpoint_like_role? and
      not infrastructure_topology_device?(type, type_id) and
      not present?(name) and not present?(hostname)
  end

  defp endpoint_attachment_candidate_device?(_device), do: false

  defp ensure_relation_family(record, relation_family)
       when is_map(record) and is_binary(relation_family) do
    metadata =
      record
      |> Map.get(:metadata)
      |> ensure_map()
      |> Map.put_new("relation_family", relation_family)
      |> Map.update("evidence_class", "inferred-segment", &normalize_topology_evidence_class/1)

    Map.put(record, :metadata, metadata)
  end

  defp infrastructure_topology_device?(type, type_id) do
    normalized_type = normalize_string(type)

    normalized_type in ["router", "switch", "access point", "firewall", "wireless controller"] or
      type_id in [10, 12, 99]
  end

  defp strong_topology_device_ids(records) when is_list(records) do
    Enum.reduce(records, MapSet.new(), fn record, acc ->
      if strong_topology_evidence_record?(record) do
        [Map.get(record, :local_device_id), Map.get(record, :neighbor_device_id)]
        |> Enum.map(&normalize_string/1)
        |> Enum.reject(&is_nil/1)
        |> Enum.reduce(acc, &MapSet.put(&2, &1))
      else
        acc
      end
    end)
  end

  defp strong_topology_evidence_record?(record) when is_map(record) do
    metadata = ensure_map(Map.get(record, :metadata))
    protocol = normalize_topology_protocol(Map.get(record, :protocol))
    source = metadata_value(metadata, "source")

    evidence_class =
      metadata_value(metadata, "evidence_class") || default_topology_evidence_class(protocol)

    evidence_class in ["direct-physical", "direct-logical", "hosted-virtual"] and
      (protocol in ["lldp", "cdp", "wireguard-derived", "unifi-api"] or
         source in ["unifi-api-uplink", "wireguard-derived", "lldp", "cdp"])
  end

  defp strong_topology_evidence_record?(_record), do: false

  defp ambiguous_neighbor?(record) do
    metadata = topology_record_metadata(record)

    Map.get(metadata, "ambiguous_client_mac") == true or
      Map.get(metadata, "neighbor_resolution_reason") == "ambiguous_name"
  end

  defp maybe_put_neighbor_id(record, :ambiguous) do
    record
    |> Map.put(:neighbor_device_id, nil)
    |> put_in([:metadata, "ambiguous_client_mac"], true)
  end

  defp maybe_put_neighbor_id(record, :ambiguous_name) do
    record
    |> Map.put(:neighbor_device_id, nil)
    |> put_in([:metadata, "neighbor_resolution_reason"], "ambiguous_name")
  end

  defp maybe_put_neighbor_id(record, uid) when is_binary(uid) do
    record
    |> Map.put(:neighbor_device_id, uid)
    |> Map.update!(
      :metadata,
      &Map.drop(&1, ["ambiguous_client_mac", "neighbor_resolution_reason"])
    )
  end

  defp maybe_put_neighbor_id(record, nil) do
    current = normalize_string(record.neighbor_device_id)

    if canonical_topology_uid?(current) do
      record
    else
      Map.put(record, :neighbor_device_id, nil)
    end
  end

  # Deterministic rule:
  # - tunnel interface name starts with "wg"
  # - same exact tunnel name appears on exactly 2 router devices
  # - each side provides at least one tunnel IP
  # Emits a single derived WireGuard edge for that pair.
  defp deterministic_wireguard_links(records, inferred) do
    context = inferred || inference_context(records)
    partition = context.partition

    interfaces =
      partition
      |> lookup_recent_wireguard_interfaces_by_partition()
      |> canonicalize_wireguard_interface_device_ids(partition)

    device_uids =
      interfaces
      |> Enum.map(fn iface ->
        normalize_string(Map.get(iface, :device_id) || Map.get(iface, "device_id"))
      end)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    devices = lookup_topology_devices_by_uid(device_uids)

    edges =
      if is_nil(inferred) and devices != [], do: current_topology_records(records), else: records

    edges
    |> infer_wireguard_tunnel_links(interfaces, devices, context)
    |> Enum.map(&Map.put(&1, :resolved_fields, :wireguard))
  rescue
    e ->
      Logger.warning("Deterministic WireGuard derivation failed: #{inspect(e)}")
      []
  end

  defp lookup_recent_wireguard_interfaces_by_partition(partition) do
    query =
      from(i in Interface,
        where: i.partition == ^partition,
        where: i.timestamp > ago(6, "hour"),
        where: ilike(i.if_name, "wg%") or ilike(i.if_descr, "wg%"),
        select: %{
          device_id: i.device_id,
          device_ip: i.device_ip,
          timestamp: i.timestamp,
          if_name: i.if_name,
          if_descr: i.if_descr,
          ip_addresses: i.ip_addresses
        }
      )

    Repo.all(query)
  end

  defp canonicalize_wireguard_interface_device_ids(interfaces, partition) do
    ips =
      interfaces
      |> Enum.filter(&wireguard_device_id_needs_resolution?/1)
      |> Enum.map(&wireguard_device_ip/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    ip_to_uid = lookup_device_uids_by_ip(ips, partition)
    Enum.map(interfaces, &put_canonical_wireguard_device_id(&1, ip_to_uid))
  end

  defp wireguard_device_id_needs_resolution?(iface) do
    iface
    |> Map.get(:device_id, Map.get(iface, "device_id"))
    |> normalize_string()
    |> canonical_topology_uid?()
    |> Kernel.not()
  end

  defp wireguard_device_ip(iface) do
    normalize_interface_ip(Map.get(iface, :device_ip) || Map.get(iface, "device_ip"))
  end

  defp put_canonical_wireguard_device_id(iface, ip_to_uid) do
    if wireguard_device_id_needs_resolution?(iface) do
      case Map.get(ip_to_uid, wireguard_device_ip(iface)) do
        uid when is_binary(uid) -> Map.put(iface, :device_id, uid)
        _ -> iface
      end
    else
      iface
    end
  end

  @doc false
  def infer_wireguard_tunnel_links(records, interfaces, devices)
      when is_list(records) and is_list(interfaces) and is_list(devices) do
    infer_wireguard_tunnel_links(records, interfaces, devices, inference_context(records))
  end

  defp infer_wireguard_tunnel_links(records, interfaces, devices, context) do
    devices_by_uid = Map.new(devices, fn d -> {normalize_string(d.uid), d} end)
    existing = existing_topology_edge_set(records)

    latest =
      interfaces
      |> Enum.map(&normalize_wireguard_interface/1)
      |> Enum.filter(&valid_wireguard_interface?/1)
      |> latest_wireguard_interfaces()

    {p2p_links, paired_keys, existing} =
      infer_wireguard_p2p_subnet_links(latest, devices_by_uid, existing, context)

    remaining =
      Enum.reject(latest, fn iface ->
        MapSet.member?(paired_keys, {iface.device_id, iface.tunnel_name})
      end)

    name_links =
      remaining
      |> Enum.group_by(& &1.tunnel_name)
      |> Enum.flat_map(&infer_wireguard_group(&1, devices_by_uid, existing, context))

    p2p_links ++ name_links
  end

  defp infer_wireguard_p2p_subnet_links(interfaces, devices_by_uid, existing, context) do
    {links31, paired31, existing} =
      infer_wireguard_p2p_pass(
        interfaces,
        &wireguard_ipv4_p2p_key(&1.tunnel_ip, 31),
        devices_by_uid,
        existing,
        context
      )

    unpaired =
      Enum.reject(interfaces, fn iface ->
        MapSet.member?(paired31, {iface.device_id, iface.tunnel_name})
      end)

    {links30, paired30, existing} =
      infer_wireguard_p2p_pass(
        unpaired,
        &wireguard_ipv4_p2p_key(&1.tunnel_ip, 30),
        devices_by_uid,
        existing,
        context
      )

    {links31 ++ links30, MapSet.union(paired31, paired30), existing}
  end

  defp infer_wireguard_p2p_pass(interfaces, key_fn, devices_by_uid, existing, context) do
    interfaces
    |> Enum.reduce(%{}, fn iface, acc ->
      case key_fn.(iface) do
        {subnet_key, host_bit} ->
          Map.update(acc, subnet_key, [{iface, host_bit}], &[{iface, host_bit} | &1])

        nil ->
          acc
      end
    end)
    |> Enum.sort_by(fn {subnet_key, _entries} -> subnet_key end)
    |> Enum.reduce({[], MapSet.new(), existing}, fn {_subnet_key, entries},
                                                    {links_acc, paired_acc, existing_acc} ->
      unique_members =
        Enum.uniq_by(entries, fn {iface, _bit} -> iface.device_id end)

      case unique_members do
        [{left, left_bit}, {right, right_bit}] when left_bit != right_bit ->
          rule =
            if left.tunnel_name == right.tunnel_name,
              do: "exact_wg_interface_name_two_router_endpoints",
              else: "wireguard_p2p_transit_subnet"

          case build_wireguard_link_pair(left, right, devices_by_uid, existing_acc, context, rule) do
            [link] ->
              edge_key = normalized_edge_key(left.device_id, right.device_id)

              next_paired =
                paired_acc
                |> MapSet.put({left.device_id, left.tunnel_name})
                |> MapSet.put({right.device_id, right.tunnel_name})

              {links_acc ++ [link], next_paired, MapSet.put(existing_acc, edge_key)}

            [] ->
              {links_acc, paired_acc, existing_acc}
          end

        _ ->
          {links_acc, paired_acc, existing_acc}
      end
    end)
  end

  defp wireguard_ipv4_p2p_key(ip, prefix_len) when is_binary(ip) do
    case :inet.parse_ipv4strict_address(String.to_charlist(ip)) do
      {:ok, {a, b, c, d}} ->
        ip_int =
          Bitwise.bor(
            Bitwise.bor(Bitwise.bsl(a, 24), Bitwise.bsl(b, 16)),
            Bitwise.bor(Bitwise.bsl(c, 8), d)
          )

        case prefix_len do
          31 ->
            {Bitwise.band(ip_int, 0xFFFFFFFE), Bitwise.band(ip_int, 1)}

          30 ->
            host = Bitwise.band(ip_int, 3)

            if host in [1, 2] do
              {Bitwise.band(ip_int, 0xFFFFFFFC), host}
            end
        end

      _ ->
        nil
    end
  end

  defp wireguard_ipv4_p2p_key(_ip, _prefix_len), do: nil

  defp normalize_wireguard_interface(iface) do
    %{
      device_id: normalize_string(Map.get(iface, :device_id) || Map.get(iface, "device_id")),
      timestamp: Map.get(iface, :timestamp) || Map.get(iface, "timestamp"),
      tunnel_name: wireguard_tunnel_name(iface),
      tunnel_ip: wireguard_tunnel_ip(iface)
    }
  end

  defp wireguard_tunnel_name(iface) do
    normalize_string(Map.get(iface, :tunnel_name) || Map.get(iface, "tunnel_name")) ||
      wireguard_name_from_iface(
        Map.get(iface, :if_name) || Map.get(iface, "if_name"),
        Map.get(iface, :if_descr) || Map.get(iface, "if_descr")
      )
  end

  defp wireguard_tunnel_ip(iface) do
    normalize_interface_ip(Map.get(iface, :tunnel_ip) || Map.get(iface, "tunnel_ip")) ||
      first_wireguard_interface_ip(
        Map.get(iface, :ip_addresses) || Map.get(iface, "ip_addresses") || []
      )
  end

  defp valid_wireguard_interface?(iface) do
    is_binary(iface.device_id) and is_binary(iface.tunnel_name) and is_binary(iface.tunnel_ip)
  end

  defp latest_wireguard_interfaces(interfaces) do
    interfaces
    |> Enum.group_by(fn iface -> {iface.device_id, iface.tunnel_name} end)
    |> Enum.map(fn {_key, rows} ->
      Enum.max_by(rows, fn row -> row.timestamp || DateTime.from_unix!(0) end)
    end)
  end

  defp infer_wireguard_group({_tunnel_name, members}, devices_by_uid, existing, context) do
    case unique_wireguard_members(members) do
      [left, right] ->
        build_wireguard_link_pair(left, right, devices_by_uid, existing, context)

      _ ->
        []
    end
  end

  defp unique_wireguard_members(members) do
    Enum.uniq_by(members, & &1.device_id)
  end

  defp build_wireguard_link_pair(
         left,
         right,
         devices_by_uid,
         existing,
         context,
         rule \\ "exact_wg_interface_name_two_router_endpoints"
       ) do
    left_device = Map.get(devices_by_uid, left.device_id)
    right_device = Map.get(devices_by_uid, right.device_id)
    edge_key = normalized_edge_key(left.device_id, right.device_id)

    if valid_wireguard_pair?(left_device, right_device, existing, edge_key) do
      emit_wireguard_link(left, right, left_device, right_device, context, rule)
    else
      []
    end
  end

  defp valid_wireguard_pair?(left_device, right_device, existing, edge_key) do
    is_map(left_device) and is_map(right_device) and
      router_type?(normalize_string(left_device.type), left_device.type_id) and
      router_type?(normalize_string(right_device.type), right_device.type_id) and
      not MapSet.member?(existing, edge_key)
  end

  defp emit_wireguard_link(left, right, left_device, right_device, context, rule) do
    {local, neighbor, local_device, neighbor_device} =
      canonical_wireguard_pair(left, right, left_device, right_device)

    local_ip = normalize_interface_ip(local_device.ip) || local.tunnel_ip
    neighbor_ip = normalize_interface_ip(neighbor_device.ip) || neighbor.tunnel_ip

    if is_binary(local_ip) and is_binary(neighbor_ip) do
      [
        build_wireguard_link(
          local,
          neighbor,
          local_ip,
          neighbor_ip,
          neighbor_device,
          context,
          rule
        )
      ]
    else
      []
    end
  end

  defp canonical_wireguard_pair(left, right, left_device, right_device) do
    if left.device_id <= right.device_id do
      {left, right, left_device, right_device}
    else
      {right, left, right_device, left_device}
    end
  end

  defp build_wireguard_link(
         local,
         neighbor,
         local_ip,
         neighbor_ip,
         neighbor_device,
         context,
         rule
       ) do
    %{
      timestamp: max_wireguard_timestamp(local.timestamp, neighbor.timestamp),
      agent_id: context.agent_id,
      gateway_id: context.gateway_id,
      partition: context.partition || "default",
      protocol: "wireguard-derived",
      local_device_ip: local_ip,
      local_device_id: local.device_id,
      local_if_index: nil,
      local_if_name: local.tunnel_name,
      neighbor_device_id: neighbor.device_id,
      neighbor_chassis_id: nil,
      neighbor_port_id: neighbor.tunnel_name,
      neighbor_port_descr: "wireguard",
      neighbor_system_name:
        first_non_blank([neighbor_device.name, neighbor_device.hostname, neighbor.device_id]),
      neighbor_mgmt_addr: neighbor_ip,
      metadata: wireguard_link_metadata(local.tunnel_name, rule),
      created_at: context.created_at
    }
  end

  defp wireguard_link_metadata(tunnel_name, rule) do
    %{
      "source" => "wireguard-derived",
      "evidence_class" => "direct-logical",
      "relation_family" => "LOGICAL_PEER",
      "rule" => rule,
      "tunnel_name" => tunnel_name,
      "confidence_tier" => "high",
      "confidence_score" => 95,
      "confidence_reason" => "deterministic_wireguard_tunnel_match"
    }
  end

  defp wireguard_name_from_iface(if_name, if_descr) do
    [if_name, if_descr]
    |> Enum.map(&normalize_string/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.find(fn name -> String.starts_with?(name, "wg") end)
  end

  defp first_wireguard_interface_ip(values) when is_list(values) do
    values
    |> Enum.map(&normalize_interface_ip/1)
    |> Enum.find(&is_binary/1)
  end

  defp first_wireguard_interface_ip(_values), do: nil

  defp max_wireguard_timestamp(a, b) do
    [a, b]
    |> Enum.filter(&match?(%DateTime{}, &1))
    |> Enum.max(fn -> DateTime.utc_now() end)
  end

  defp existing_topology_edge_set(records) do
    Enum.reduce(records, MapSet.new(), fn record, acc ->
      local_uid = normalize_string(record.local_device_id)
      neighbor_uid = normalize_string(record.neighbor_device_id)

      if local_uid && neighbor_uid do
        MapSet.put(acc, normalized_edge_key(local_uid, neighbor_uid))
      else
        acc
      end
    end)
  end

  defp inference_context(records) do
    newest_timestamp =
      records
      |> Enum.map(& &1.timestamp)
      |> Enum.reject(&is_nil/1)
      |> Enum.max(fn -> DateTime.utc_now() end)

    %{
      timestamp: newest_timestamp,
      agent_id: first_present(records, & &1.agent_id),
      gateway_id: first_present(records, & &1.gateway_id),
      partition: first_present(records, & &1.partition) || "default",
      created_at: DateTime.truncate(DateTime.utc_now(), :microsecond)
    }
  end

  defp first_present(records, accessor) when is_function(accessor, 1) do
    records
    |> Enum.map(accessor)
    |> Enum.find(&present?/1)
  end

  defp lookup_topology_devices_by_uid([]), do: []

  defp lookup_topology_devices_by_uid(uids) do
    query =
      from(d in Device,
        where: d.uid in ^uids and is_nil(d.deleted_at),
        select: %{
          uid: d.uid,
          management_device_id: d.management_device_id,
          ip: d.ip,
          name: d.name,
          hostname: d.hostname,
          type: d.type,
          type_id: d.type_id,
          metadata: d.metadata
        }
      )

    Repo.all(query)
  end

  defp router_type?(type, type_id), do: type_id == 12 or type == "router"

  defp metadata_value(metadata, key) when is_map(metadata) and is_binary(key) do
    metadata
    |> Map.get(key)
    |> normalize_string()
  end

  defp metadata_value(_, _), do: nil

  defp normalized_edge_key(a, b) when is_binary(a) and is_binary(b) do
    if a <= b, do: {a, b}, else: {b, a}
  end

  defp normalize_interface_ip(nil), do: nil
  defp normalize_interface_ip(""), do: nil

  defp normalize_interface_ip(value) when is_binary(value) do
    value
    |> String.trim()
    |> case do
      "" ->
        nil

      trimmed ->
        trimmed
        |> String.split("/", parts: 2)
        |> List.first()
        |> case do
          "" -> nil
          ip -> ip
        end
    end
  end

  defp normalize_interface_ip(value) do
    value
    |> to_string()
    |> normalize_interface_ip()
  end

  defp first_non_blank(values) when is_list(values) do
    values
    |> Enum.find(fn value ->
      value
      |> normalize_string()
      |> is_binary()
    end)
    |> case do
      nil -> nil
      value -> String.trim(to_string(value))
    end
  end

  @doc false
  def resolve_topology_records(records, device_index)
      when is_list(records) and is_map(device_index) do
    records
    |> resolve_topology_endpoints(device_index)
    |> Enum.map(&public_topology_record/1)
  end

  defp mark_resolved_field(record, field, evidence) do
    Map.update(record, :resolved_fields, %{field => evidence}, &Map.put(&1, field, evidence))
  end

  defp resolved_endpoint(record, field, {:address, uid}, ip) do
    {mark_resolved_field(record, field, {public_topology_record(record), ip}), uid}
  end

  defp resolved_endpoint(record, field, uid, _ip) when is_binary(uid) do
    if record[field] == uid do
      {record, uid}
    else
      {mark_resolved_field(record, field, {public_topology_record(record), nil}), uid}
    end
  end

  defp resolved_endpoint(record, _field, uid, _ip), do: {record, uid}

  defp resolve_topology_endpoints(records, device_index) do
    # For topology, we keep records even if we can't resolve neighbor (it may be external).
    # Local endpoint must resolve to a canonical active device.
    records
    |> Enum.map(fn record ->
      partition = topology_record_partition(record)

      local_uid =
        resolve_topology_uid(
          record.local_device_id,
          record.local_device_ip,
          nil,
          nil,
          device_index
        ) || fallback_topology_uid(record.local_device_ip, partition)

      neighbor_uid =
        resolve_topology_uid(
          record.neighbor_device_id,
          record.neighbor_mgmt_addr,
          record.neighbor_system_name,
          record.neighbor_chassis_id,
          device_index,
          record
        )

      {record, local_uid} =
        resolved_endpoint(record, :local_device_id, local_uid, record.local_device_ip)

      {record, neighbor_uid} =
        resolved_endpoint(record, :neighbor_device_id, neighbor_uid, record.neighbor_mgmt_addr)

      if local_uid do
        record
        |> preserve_source_endpoint_ids()
        |> Map.put(:local_device_id, local_uid)
        |> maybe_put_neighbor_id(neighbor_uid)
      else
        Logger.debug(
          "No canonical device found for topology local endpoint id=#{inspect(record.local_device_id)} ip=#{inspect(record.local_device_ip)}"
        )

        nil
      end
    end)
    |> Enum.reject(&is_nil/1)
  end

  @alias_ip_mac_guarded_sources ~w(snmp-arp-fdb unifi-api-port-table unifi-api-wireless-client unifi-api-wired-client)

  defp resolve_topology_uid(
         candidate_uid,
         candidate_ip,
         candidate_name,
         candidate_chassis,
         index,
         record \\ nil
       ) do
    uid = normalize_string(candidate_uid)
    chassis = normalize_mac(candidate_chassis)
    normalized_ip = normalize_string(candidate_ip)
    mac_uid = resolve_topology_uid_match(index.mac_to_uid, chassis)
    ip_uid = resolve_topology_uid_match(index.ip_to_uid, normalized_ip)

    alias_ip_uid =
      resolve_topology_uid_match(Map.get(index, :alias_ip_to_uid, %{}), normalized_ip)

    resolve_topology_uid_match(index.uid_to_uid, uid) ||
      canonical_topology_uid_or_nil(uid) ||
      client_owner(index, record, chassis, normalized_ip) ||
      neighbor_mac_or_ip_uid(chassis, mac_uid, ip_uid, alias_ip_uid, record) ||
      resolve_topology_name_match(candidate_name, topology_record_partition(record), index)
  end

  # An attachment identifies a client within a partition. When a MAC has
  # multiple owners, trust only a unique pair supplied by the controller.
  # Do not break ties by device ID, hostname, or a separately learned alias.
  # An unavailable lookup is not an absent owner, so only a registration that
  # did load can still name the client.
  defp client_owner(index, record, mac, ip) when is_binary(mac) and is_map(record) do
    if controller_client?(record) do
      claims = index |> Map.get(:client_owners, %{}) |> Map.get(mac, %{})
      partition = normalize_partition(topology_record_partition(record))
      registered = Map.get(claims, {:registered, partition})

      cond do
        is_binary(registered) -> registered
        Map.get(index, :client_owners_unavailable, false) -> :ambiguous
        claims == %{} -> nil
        true -> claimed_client_owner(claims, registered, partition, ip, record)
      end
    end
  end

  defp client_owner(_index, _record, _mac, _ip), do: nil

  defp claimed_client_owner(claims, registered, partition, ip, record) do
    case registered || Map.get(claims, partition) do
      nil -> :ambiguous
      :ambiguous -> client_pair(claims, partition, ip, topology_record_metadata(record))
      uid -> uid
    end
  end

  defp controller_client?(record) do
    metadata_value(topology_record_metadata(record), "source") in [
      "unifi-api-wireless-client",
      "unifi-api-wired-client"
    ]
  end

  defp client_pair(claims, partition, ip, metadata) do
    if valid_alias_ip?(ip) and not weak_l2_neighbor_identity?(metadata) do
      case Map.get(claims, {partition, Address.key(ip)}, :ambiguous) do
        uid when is_binary(uid) -> {:address, uid}
        other -> other
      end
    else
      :ambiguous
    end
  end

  # Chassis MAC is L2 identity. When it names a different device than the
  # neighbor IP, the IP is hearsay (stale ARP, cross-subnet FDB) and must not
  # win. When the MAC is unknown, weak L2 evidence also must not fall back to
  # IP — that fallback is what drew a farm switch to a dead MikroTik.
  # Similarly, alias-derived IPs (DeviceAliasState / discovered_interfaces) must
  # not shortcut L2 endpoint sightings carrying an unknown MAC; those must pass
  # through endpoint promotion so MAC conflicts are rejected and safe bindings
  # register the MAC through DIRE.
  defp neighbor_mac_or_ip_uid(chassis, mac_uid, ip_uid, alias_ip_uid, record) do
    metadata = topology_record_metadata(record)

    cond do
      is_binary(mac_uid) ->
        mac_uid

      is_binary(chassis) and weak_l2_neighbor_identity?(metadata) ->
        nil

      is_binary(ip_uid) ->
        {:address, ip_uid}

      is_binary(chassis) and alias_ip_mac_guarded_source?(metadata) ->
        nil

      is_binary(alias_ip_uid) ->
        {:address, alias_ip_uid}

      true ->
        nil
    end
  end

  defp alias_ip_mac_guarded_source?(metadata) when is_map(metadata) do
    metadata_value(metadata, "source") in @alias_ip_mac_guarded_sources
  end

  defp topology_record_metadata(%{metadata: metadata}) when is_map(metadata), do: metadata
  defp topology_record_metadata(%{"metadata" => metadata}) when is_map(metadata), do: metadata
  defp topology_record_metadata(_), do: %{}

  defp resolve_topology_uid_match(_index_map, nil), do: nil

  defp resolve_topology_uid_match(index_map, value),
    do: canonical_uid_from_index(index_map, value)

  defp canonical_topology_uid_or_nil(uid) do
    if is_binary(uid) and canonical_topology_uid?(uid), do: uid
  end

  defp resolve_topology_name_match(candidate_name, partition, index) do
    normalized_partition = normalize_partition(partition)

    candidate_name
    |> topology_name_candidates()
    |> Enum.find_value(fn name ->
      case Map.get(index.name_to_uid, {normalized_partition, name}) do
        :ambiguous ->
          :ambiguous_name

        uid ->
          canonical_topology_uid_or_nil(normalize_string(uid))
      end
    end)
  end

  defp preserve_source_endpoint_ids(record) when is_map(record) do
    metadata =
      record
      |> Map.get(:metadata, %{})
      |> case do
        map when is_map(map) -> map
        _ -> %{}
      end

    metadata =
      metadata
      |> maybe_put_metadata_value("source_local_uid", normalize_string(record.local_device_id))
      |> maybe_put_metadata_value(
        "source_target_uid",
        normalize_string(record.neighbor_device_id)
      )

    Map.put(record, :metadata, metadata)
  end

  defp canonical_topology_uid?(uid) when is_binary(uid) do
    IdentityReconciler.serviceradar_uuid?(uid) or IdentityReconciler.service_device_id?(uid)
  end

  defp canonical_topology_uid?(_uid), do: false

  defp fallback_topology_uid(candidate_ip, partition) do
    ip = normalize_string(candidate_ip)

    if is_binary(ip) do
      uid =
        IdentityReconciler.generate_deterministic_device_id(%{
          agent_id: nil,
          armis_id: nil,
          integration_id: nil,
          netbox_id: nil,
          mac: nil,
          ip: ip,
          partition: normalize_partition(partition)
        })

      {:address, uid}
    end
  end

  defp topology_record_partition(record) when is_map(record) do
    Map.get(record, :partition) || Map.get(record, "partition")
  end

  defp topology_record_partition(_), do: nil

  @doc false
  def build_topology_device_index(records) do
    ips =
      records
      |> Enum.flat_map(
        &[normalize_string(&1.local_device_ip), normalize_string(&1.neighbor_mgmt_addr)]
      )
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    uids =
      records
      |> Enum.flat_map(
        &[normalize_string(&1.local_device_id), normalize_string(&1.neighbor_device_id)]
      )
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    names =
      records
      |> Enum.flat_map(fn record ->
        topology_name_candidates(record.neighbor_system_name)
      end)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    macs =
      records
      |> Enum.map(&normalize_mac(&1.neighbor_chassis_id))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    if ips == [] and uids == [] and names == [] and macs == [] do
      empty_topology_device_index()
    else
      partitions = topology_record_partitions(records)

      macs
      |> build_identifier_topology_index(ips, partitions)
      |> merge_device_topology_index(records, partitions, ips, uids, names, macs)
    end
  end

  defp merge_device_topology_index(identifier_index, records, partitions, ips, uids, names, macs) do
    partitions
    |> topology_device_lookup_queries(ips, uids, names, macs)
    |> Enum.flat_map(&Repo.all/1)
    |> Enum.uniq_by(& &1.uid)
    |> build_topology_device_index_maps(identifier_index)
    |> merge_client_owner_index(records)
    |> merge_alias_state_topology_index(ips, partitions)
    |> merge_interface_ip_topology_index(ips, partitions)
  rescue
    e ->
      Logger.warning("Topology device index lookup failed: #{inspect(e)}")

      identifier_index
      |> Map.take([:client_owners])
      |> Map.merge(empty_topology_device_index())
      |> Map.put(:client_owners_unavailable, true)
  end

  @doc false
  def topology_device_lookup_queries([], _ips, _uids, _names, _macs), do: []

  def topology_device_lookup_queries(partitions, ips, uids, names, macs) do
    Enum.reject(
      [
        topology_devices_by_ip_query(partitions, ips),
        topology_devices_by_uid_query(partitions, uids),
        topology_devices_by_name_query(partitions, names),
        topology_devices_by_mac_query(partitions, macs)
      ],
      &is_nil/1
    )
  end

  defp topology_devices_by_ip_query(_partitions, []), do: nil

  defp topology_devices_by_ip_query(partitions, ips) do
    partitions
    |> topology_device_base_query()
    |> where([d], not is_nil(d.ip) and d.ip != "")
    |> where([d], d.ip in ^ips)
  end

  defp topology_devices_by_uid_query(_partitions, []), do: nil

  defp topology_devices_by_uid_query(partitions, uids) do
    partitions
    |> topology_device_base_query()
    |> where([d], d.uid in ^uids)
  end

  defp topology_devices_by_name_query(_partitions, []), do: nil

  defp topology_devices_by_name_query(partitions, names) do
    # Expression and predicate must match ocsf_devices_topology_names_gin_idx.
    partitions
    |> topology_device_base_query()
    |> where(
      [d],
      not is_nil(d.name) or not is_nil(d.hostname) or
        not is_nil(fragment("?->>'sys_name'", d.metadata)) or
        not is_nil(fragment("?->>'sysName'", d.metadata))
    )
    |> where(
      [d],
      fragment(
        """
        ARRAY[
          lower(btrim(?, E' \\t\\n\\r\\f\\x0b')),
          split_part(lower(btrim(?, E' \\t\\n\\r\\f\\x0b')), '.', 1),
          lower(btrim(?, E' \\t\\n\\r\\f\\x0b')),
          split_part(lower(btrim(?, E' \\t\\n\\r\\f\\x0b')), '.', 1),
          lower(btrim(?->>'sys_name', E' \\t\\n\\r\\f\\x0b')),
          split_part(lower(btrim(?->>'sys_name', E' \\t\\n\\r\\f\\x0b')), '.', 1),
          lower(btrim(?->>'sysName', E' \\t\\n\\r\\f\\x0b')),
          split_part(lower(btrim(?->>'sysName', E' \\t\\n\\r\\f\\x0b')), '.', 1)
        ] && CAST(? AS text[])
        """,
        d.name,
        d.name,
        d.hostname,
        d.hostname,
        d.metadata,
        d.metadata,
        d.metadata,
        d.metadata,
        ^names
      )
    )
  end

  defp topology_devices_by_mac_query(_partitions, []), do: nil

  defp topology_devices_by_mac_query(partitions, macs) do
    # Token expression and predicate must match ocsf_devices_normalized_macs_gin_idx.
    # The exact recheck preserves single-MAC equality semantics (multi-MAC rows
    # matched by the token GIN index must not join the general index).
    partitions
    |> topology_device_base_query()
    |> where([d], not is_nil(d.mac))
    |> where(
      [d],
      fragment(
        "regexp_split_to_array(upper(translate(?, ':-.', '')), '[,;[:space:]]+') && CAST(? AS text[])",
        d.mac,
        ^macs
      )
    )
    |> where(
      [d],
      fragment("upper(translate(?, ':-.', '')) = ANY(CAST(? AS text[]))", d.mac, ^macs)
    )
  end

  defp topology_device_base_query(partitions) do
    from(d in Device,
      where: is_nil(d.deleted_at),
      where: d.partition in ^partitions,
      select: %{
        uid: d.uid,
        partition: d.partition,
        ip: d.ip,
        name: d.name,
        hostname: d.hostname,
        mac: d.mac,
        metadata: d.metadata
      }
    )
  end

  # A device column can hold several MACs. These rows only claim controller
  # clients; they do not join the general MAC, IP and name indexes. The token
  # expression must match ocsf_devices_display_mac_tokens_gin_idx.
  @doc false
  def merge_client_owner_index(index, records) do
    macs =
      for record <- records,
          controller_client?(record),
          mac = normalize_mac(record.neighbor_chassis_id),
          uniq: true,
          do: mac

    if macs == [] do
      index
    else
      query =
        from(d in Device,
          where: is_nil(d.deleted_at),
          where: not is_nil(d.mac),
          where:
            fragment(
              "regexp_split_to_array(upper(translate(?, ':-.', '')), '[,;[:space:]]+') && CAST(? AS text[])",
              d.mac,
              ^macs
            ),
          select: %{uid: d.uid, partition: d.partition, ip: d.ip, mac: d.mac}
        )

      query
      |> Repo.all()
      |> index_client_owners(index)
    end
  rescue
    e ->
      Logger.warning("Topology client owner lookup failed: #{inspect(e)}")
      Map.put(index, :client_owners_unavailable, true)
  end

  defp topology_record_partitions(records) do
    records
    |> Enum.map(&normalize_partition(topology_record_partition(&1)))
    |> Enum.uniq()
  end

  defp topology_identifiers(macs, ips) do
    from(di in DeviceIdentifier,
      join: d in Device,
      on: d.uid == di.device_id,
      where: is_nil(d.deleted_at),
      where:
        (di.identifier_type == ^"mac" and di.identifier_value in ^macs) or
          (di.identifier_type == ^"ip" and di.identifier_value in ^ips),
      select: {di.identifier_type, di.identifier_value, di.device_id, di.partition}
    )
  end

  # Identifier-aware neighbor resolution: consult the canonical identity graph
  # (platform.device_identifiers) for the payload's MACs and IPs so a sighting
  # carrying a registered secondary identifier binds to its device. MAC values
  # are byte-identical to the index keys (12 uppercase hex). Kept in its own
  # rescue so a failure here degrades to the ocsf-only index instead of
  # killing all binding for the payload. Controller clients stay unresolved
  # then, because a column claim cannot rule out a registered owner.
  defp build_identifier_topology_index(macs, ips, partitions) do
    if macs == [] and ips == [] do
      empty_topology_device_index()
    else
      macs
      |> topology_identifiers(ips)
      |> where([di], di.partition in ^partitions)
      |> Repo.all()
      |> Enum.sort()
      |> Enum.reduce(empty_topology_device_index(), fn {type, value, device_id, partition}, acc ->
        uid = normalize_string(device_id)

        if canonical_topology_uid?(uid) do
          case to_string(type) do
            "mac" ->
              acc
              |> put_topology_index_entry(:mac_to_uid, value, uid)
              |> put_client_owner(value, {:registered, normalize_partition(partition)}, uid)

            "ip" ->
              put_topology_index_entry(acc, :ip_to_uid, value, uid)

            _ ->
              acc
          end
        else
          acc
        end
      end)
    end
  rescue
    e ->
      Logger.warning("Topology identifier index lookup failed: #{inspect(e)}")
      Map.put(empty_topology_device_index(), :client_owners_unavailable, true)
  end

  # Identifier-graph entries seed the base index FIRST; ocsf_devices rows fold
  # in afterwards with Map.put_new (first-wins) semantics, so a registered
  # identifier beats a direct-column match for the same key while the direct
  # columns remain the fallback for everything else. Public (@doc false) so the
  # merge precedence stays pinned by unit tests.
  @doc false
  def build_topology_device_index_maps(rows, base_index \\ empty_topology_device_index()) do
    rows
    |> Enum.sort_by(&topology_index_row_rank/1)
    |> Enum.reduce(base_index, fn row, acc ->
      partition = normalize_partition(Map.get(row, :partition))
      uid = normalize_string(row.uid)
      ip = normalize_string(row.ip)
      mac = normalize_mac(row.mac)

      metadata = if is_map(Map.get(row, :metadata)), do: row.metadata, else: %{}

      name_candidates =
        row.name
        |> topology_name_candidates()
        |> Kernel.++(topology_name_candidates(row.hostname))
        |> Kernel.++(topology_name_candidates(Map.get(metadata, "sys_name")))
        |> Kernel.++(topology_name_candidates(Map.get(metadata, "sysName")))
        |> Enum.uniq()

      if canonical_topology_uid?(uid) do
        acc
        |> put_topology_index_entry(:uid_to_uid, uid)
        |> put_topology_index_entry(:ip_to_uid, ip, uid)
        |> put_topology_index_entry(:mac_to_uid, mac, uid)
        |> put_topology_name_entries(partition, name_candidates, uid)
      else
        acc
      end
    end)
  end

  # Registered identifiers stay authoritative within their own partition.
  # Column claims that conflict remain ambiguous across duplicate rows.
  @doc false
  def index_client_owners(rows, index) do
    rows
    |> Enum.filter(&canonical_topology_uid?(normalize_string(&1.uid)))
    |> Enum.reduce(index, &index_client_owner(&2, &1))
  end

  defp index_client_owner(index, row) do
    uid = normalize_string(row.uid)
    address = Address.key(row.ip)
    partition = normalize_partition(Map.get(row, :partition))

    row.mac
    |> Mac.normalize_mac_list()
    |> Enum.reduce(index, fn mac, acc ->
      acc
      |> put_client_owner(mac, partition, uid)
      |> put_client_owner(mac, {partition, address}, uid)
    end)
  end

  defp put_client_owner(index, mac, key, uid) do
    owners = Map.get(index, :client_owners, %{})
    claims = owners |> Map.get(mac, %{}) |> put_client_claim(key, uid)
    Map.put(index, :client_owners, Map.put(owners, mac, claims))
  end

  defp put_client_claim(claims, key, uid) do
    Map.update(claims, key, uid, fn
      ^uid -> uid
      _conflict -> :ambiguous
    end)
  end

  defp merge_alias_state_topology_index(index, [], _partitions), do: index

  defp merge_alias_state_topology_index(index, ips, partitions) do
    valid_ips = Enum.filter(ips, &AliasPolicy.valid_alias_ip?/1)

    if valid_ips == [] do
      index
    else
      query =
        from(das in DeviceAliasState,
          join: d in Device,
          on: d.uid == das.device_id,
          where: is_nil(d.deleted_at),
          where: das.partition in ^partitions,
          where: das.alias_type in [:ip, :interface_ip],
          where: das.state in [:detected, :confirmed, :updated],
          where: das.alias_value in ^valid_ips,
          select: {das.alias_value, das.device_id, das.state}
        )

      query
      |> Repo.all()
      |> Enum.group_by(&elem(&1, 0))
      |> Enum.reduce(index, fn {ip, entries}, acc ->
        case unique_canonical_alias_uid(entries) do
          uid when is_binary(uid) -> put_topology_index_entry(acc, :alias_ip_to_uid, ip, uid)
          nil -> acc
        end
      end)
    end
  rescue
    e ->
      Logger.warning("Topology alias-state index lookup failed: #{inspect(e)}")
      index
  end

  defp unique_canonical_alias_uid(entries) do
    uids =
      entries
      |> Enum.map(fn {_ip, device_id, _state} -> normalize_string(device_id) end)
      |> Enum.filter(&canonical_topology_uid?/1)
      |> Enum.uniq()

    case uids do
      [uid] -> uid
      _ -> nil
    end
  end

  defp merge_interface_ip_topology_index(index, [], _partitions), do: index

  defp merge_interface_ip_topology_index(index, ips, partitions) do
    valid_ips = Enum.filter(ips, &AliasPolicy.valid_alias_ip?/1)

    if valid_ips == [] do
      index
    else
      ip_set = MapSet.new(valid_ips)

      query =
        from(i in Interface,
          join: d in Device,
          on: d.uid == i.device_id,
          where: is_nil(d.deleted_at),
          where: i.partition in ^partitions,
          where: i.timestamp > ago(24, "hour"),
          where: fragment("? && ?", i.ip_addresses, ^valid_ips),
          select: {i.device_id, i.ip_addresses}
        )

      query
      |> Repo.all()
      |> Enum.reduce(%{}, fn {device_id, iface_ips}, by_ip ->
        uid = normalize_string(device_id)

        if canonical_topology_uid?(uid) and is_list(iface_ips) do
          Enum.reduce(iface_ips, by_ip, fn raw_ip, acc ->
            ip = normalize_interface_ip(raw_ip)

            if is_binary(ip) and MapSet.member?(ip_set, ip) do
              Map.update(acc, ip, MapSet.new([uid]), &MapSet.put(&1, uid))
            else
              acc
            end
          end)
        else
          by_ip
        end
      end)
      |> Enum.reduce(index, fn {ip, uid_set}, acc ->
        case MapSet.to_list(uid_set) do
          [uid] -> put_topology_index_entry(acc, :alias_ip_to_uid, ip, uid)
          _ -> acc
        end
      end)
    end
  rescue
    e ->
      Logger.warning("Topology interface-IP index lookup failed: #{inspect(e)}")
      index
  end

  defp canonical_uid_from_index(index_map, key) when is_map(index_map) do
    case index_map |> Map.get(key) |> normalize_string() do
      uid when is_binary(uid) ->
        if canonical_topology_uid?(uid), do: uid

      _ ->
        nil
    end
  end

  defp topology_index_row_rank(row) do
    uid = normalize_string(row.uid)
    metadata = if is_map(Map.get(row, :metadata)), do: Map.get(row, :metadata), else: %{}
    identity_source = normalize_string(Map.get(metadata, "identity_source"))
    identity_state = normalize_string(Map.get(metadata, "identity_state"))

    provisional_rank =
      if identity_source == "mapper_topology_sighting" do
        1
      else
        0
      end

    uid_rank =
      if is_binary(uid) and String.starts_with?(uid, "sr:") do
        0
      else
        1
      end

    state_rank =
      case identity_state do
        "canonical" -> 0
        "provisional" -> 1
        _ -> 2
      end

    {provisional_rank, uid_rank, state_rank, uid || ""}
  end

  defp empty_topology_device_index do
    %{
      uid_to_uid: %{},
      ip_to_uid: %{},
      alias_ip_to_uid: %{},
      name_to_uid: %{},
      mac_to_uid: %{}
    }
  end

  defp put_topology_name_entries(index, partition, names, uid) do
    Enum.reduce(names, index, fn name, acc ->
      put_topology_name_entry(acc, {partition, name}, uid)
    end)
  end

  defp put_topology_name_entry(index, key, uid) do
    Map.update(index, :name_to_uid, %{key => uid}, fn entries ->
      Map.update(entries, key, uid, fn
        ^uid -> uid
        _conflict -> :ambiguous
      end)
    end)
  end

  defp put_topology_index_entry(index, bucket, value) do
    put_topology_index_entry(index, bucket, value, value)
  end

  defp put_topology_index_entry(index, _bucket, nil, _uid), do: index

  defp put_topology_index_entry(index, bucket, value, uid) do
    Map.update(index, bucket, %{value => uid}, fn entries ->
      Map.put_new(entries, value, uid)
    end)
  end

  defp topology_name_candidates(name) do
    case normalize_string(name) do
      nil ->
        []

      normalized ->
        short =
          case String.split(normalized, ".", parts: 2) do
            [single] -> single
            [first, _rest] -> first
          end

        [normalized, short]
        |> Enum.reject(&(&1 == ""))
        |> Enum.uniq()
    end
  end

  defp normalize_string(nil), do: nil
  defp normalize_string(""), do: nil

  defp normalize_string(value) when is_binary(value) do
    value
    |> String.trim()
    |> case do
      "" ->
        nil

      trimmed ->
        normalized = String.downcase(trimmed)

        if normalized in ["nil", "null", "undefined"] do
          nil
        else
          normalized
        end
    end
  end

  defp normalize_string(value) do
    value
    |> to_string()
    |> normalize_string()
  end

  defp build_topology_records(updates) do
    updates
    |> Enum.reduce([], fn update, acc ->
      case normalize_topology(update) do
        nil -> acc
        record -> [record | acc]
      end
    end)
    |> Enum.reverse()
    |> prune_unattributed_unifi_links()
    |> infer_reverse_interface_hints()
  end

  @doc false
  def sanitize_topology_records(records) when is_list(records) do
    Enum.map(records, &sanitize_topology_record/1)
  end

  defp sanitize_topology_record(record) when is_map(record) do
    local_candidate = normalize_string(Map.get(record, :local_device_id))
    neighbor_candidate = normalize_string(Map.get(record, :neighbor_device_id))

    metadata =
      record
      |> Map.get(:metadata, %{})
      |> case do
        map when is_map(map) -> map
        _ -> %{}
      end
      |> maybe_put_metadata_value("source_local_uid", local_candidate)
      |> maybe_put_metadata_value("source_target_uid", neighbor_candidate)

    record
    |> Map.put(:metadata, metadata)
    |> Map.put(:local_device_id, sanitize_topology_candidate_uid(local_candidate))
    |> Map.put(:neighbor_device_id, sanitize_topology_candidate_uid(neighbor_candidate))
  end

  defp sanitize_topology_record(record), do: record

  defp sanitize_topology_candidate_uid(uid) when is_binary(uid) do
    if canonical_topology_uid?(uid), do: uid
  end

  defp sanitize_topology_candidate_uid(_), do: nil

  @doc false
  def prune_unattributed_unifi_links(records) when is_list(records) do
    attributed_pairs = attributed_topology_pairs(records)
    Enum.reject(records, &shadowed_unattributed_unifi_record?(&1, attributed_pairs))
  end

  def prune_unattributed_unifi_links(records), do: records

  @doc false
  def infer_reverse_interface_hints(records) when is_list(records) do
    hints = reverse_hint_map(records)
    Enum.map(records, &apply_reverse_hint(&1, hints))
  end

  def infer_reverse_interface_hints(records), do: records

  defp attributed_topology_pairs(records) do
    Enum.reduce(records, MapSet.new(), &put_attributed_topology_pair/2)
  end

  defp put_attributed_topology_pair(record, acc) do
    if attributed_snmp_like_record?(record) do
      case topology_pair_key(record) do
        nil -> acc
        key -> MapSet.put(acc, key)
      end
    else
      acc
    end
  end

  defp shadowed_unattributed_unifi_record?(record, attributed_pairs) do
    unattributed_unifi_record?(record) and
      case topology_pair_key(record) do
        nil -> false
        key -> MapSet.member?(attributed_pairs, key)
      end
  end

  defp reverse_hint_map(records) do
    Enum.reduce(records, %{}, &put_reverse_hint/2)
  end

  defp put_reverse_hint(record, acc) do
    local = normalize_string(Map.get(record, :local_device_id))
    neighbor = normalize_string(Map.get(record, :neighbor_device_id))
    hint = reverse_port_hint(record)

    if is_binary(local) and is_binary(neighbor) and is_binary(hint) do
      key = {neighbor, local}
      rank = reverse_port_hint_rank(record)

      case Map.get(acc, key) do
        nil ->
          Map.put(acc, key, {hint, rank})

        {_existing_hint, existing_rank} when rank >= existing_rank ->
          Map.put(acc, key, {hint, rank})

        _ ->
          acc
      end
    else
      acc
    end
  end

  defp apply_reverse_hint(record, hints) do
    if reverse_hint_needed?(record) do
      reverse_hint_record(record, hints)
    else
      record
    end
  end

  defp reverse_hint_record(record, hints) do
    local = normalize_string(Map.get(record, :local_device_id))
    neighbor = normalize_string(Map.get(record, :neighbor_device_id))

    case Map.get(hints, {local, neighbor}) do
      {hint, _rank} ->
        metadata = record |> Map.get(:metadata, %{}) |> Map.put("local_if_name_inferred", hint)
        %{record | local_if_name: hint, metadata: metadata}

      _ ->
        record
    end
  end

  defp reverse_hint_needed?(record) when is_map(record) do
    if_index = Map.get(record, :local_if_index)
    if_name = normalize_string(Map.get(record, :local_if_name))

    is_binary(normalize_string(Map.get(record, :local_device_id))) and
      is_binary(normalize_string(Map.get(record, :neighbor_device_id))) and
      (not is_integer(if_index) or if_index <= 0) and not is_binary(if_name)
  end

  defp reverse_hint_needed?(_), do: false

  defp reverse_port_hint(record) when is_map(record) do
    decode_hex_port_id(Map.get(record, :neighbor_port_id)) ||
      normalize_string(Map.get(record, :neighbor_port_id)) ||
      normalize_string(Map.get(record, :neighbor_port_descr))
  end

  defp reverse_port_hint_rank(record) when is_map(record) do
    protocol = normalize_topology_protocol(Map.get(record, :protocol))

    protocol_rank =
      case protocol do
        "lldp" -> 3
        "cdp" -> 3
        "snmp-l2" -> 2
        _ -> 1
      end

    confidence_rank =
      case metadata_value(Map.get(record, :metadata), "confidence_tier") do
        "high" -> 3
        "medium" -> 2
        "low" -> 1
        _ -> 0
      end

    protocol_rank * 10 + confidence_rank
  end

  # Some LLDP/CDP identifiers are colon-delimited hex bytes (e.g. "50:6f:72:74:20:31" -> "Port 1").
  defp decode_hex_port_id(value) when is_binary(value) do
    trimmed = String.trim(value)

    with true <- String.contains?(trimmed, ":"),
         parts = String.split(trimmed, ":", trim: true),
         true <- parts != [],
         true <- Enum.all?(parts, &(String.length(&1) == 2)),
         ints = Enum.map(parts, &Integer.parse(&1, 16)),
         true <- Enum.all?(ints, &match?({_, ""}, &1)) do
      ints
      |> Enum.map(fn {i, _} -> i end)
      |> :binary.list_to_bin()
      |> normalize_string()
    else
      _ -> nil
    end
  end

  defp decode_hex_port_id(_), do: nil

  defp attributed_snmp_like_record?(record) when is_map(record) do
    normalize_topology_protocol(record.protocol) != "unifi-api" and
      is_integer(record.local_if_index) and record.local_if_index > 0
  end

  defp attributed_snmp_like_record?(_record), do: false

  defp unattributed_unifi_record?(record) when is_map(record) do
    if_index = record.local_if_index
    if_name = normalize_string(record.local_if_name)

    normalize_topology_protocol(record.protocol) == "unifi-api" and
      (not is_integer(if_index) or if_index <= 0) and not is_binary(if_name)
  end

  defp unattributed_unifi_record?(_record), do: false

  defp topology_pair_key(record) when is_map(record) do
    left = normalize_string(record.local_device_id) || normalize_string(record.local_device_ip)

    right =
      normalize_string(record.neighbor_device_id) || normalize_string(record.neighbor_mgmt_addr)

    if is_binary(left) and is_binary(right) do
      if left <= right, do: {left, right}, else: {right, left}
    end
  end

  defp topology_pair_key(_record), do: nil

  @doc false
  def normalize_interface(update) when is_map(update) do
    raw_ip_addresses = get_list(update, ["ip_addresses", :ip_addresses])

    metadata =
      update
      |> get_map(["metadata", :metadata])
      |> sanitize_interface_metadata(update)

    known_cidrs = AliasPolicy.interface_known_cidrs(raw_ip_addresses, metadata)
    ip_addresses = Enum.reject(raw_ip_addresses, &AliasPolicy.broadcast_ip?(&1, known_cidrs))
    metadata = maybe_put_inferred_ip_cidrs(metadata, known_cidrs)

    if_type =
      get_integer(update, ["if_type", :if_type]) ||
        get_integer(metadata, ["if_type", :if_type])

    if_name = get_string(update, ["if_name", :if_name])
    if_descr = get_string(update, ["if_descr", :if_descr])
    if_index = get_integer(update, ["if_index", :if_index])
    {if_type_name, interface_kind} = classify_if_type(if_type, if_name)
    interface_uid = build_interface_uid(if_index, if_name, if_descr)
    speed_bps = get_integer(update, ["speed_bps", :speed_bps])
    if_speed = get_integer(update, ["if_speed", :if_speed])

    timestamp = parse_timestamp(get_value(update, ["timestamp", :timestamp]))
    if_oper_status = get_integer(update, ["if_oper_status", :if_oper_status])

    record =
      Map.merge(
        %{
          timestamp: timestamp,
          device_id: get_string(update, ["device_id", :device_id]),
          interface_uid: interface_uid,
          agent_id: get_string(update, ["agent_id", :agent_id]),
          gateway_id: get_string(update, ["gateway_id", :gateway_id]),
          partition: get_string(update, ["partition", :partition]) || "default",
          device_ip: get_string(update, ["device_ip", :device_ip]),
          if_index: if_index,
          if_name: if_name,
          if_descr: if_descr,
          if_alias: get_string(update, ["if_alias", :if_alias]),
          if_speed: if_speed,
          speed_bps: speed_bps || if_speed,
          if_phys_address: get_string(update, ["if_phys_address", :if_phys_address]),
          ip_addresses: ip_addresses,
          if_admin_status: get_integer(update, ["if_admin_status", :if_admin_status]),
          if_oper_status: if_oper_status,
          if_type: if_type,
          if_type_name: if_type_name,
          interface_kind: interface_kind,
          mtu: get_integer(update, ["mtu", :mtu]) || get_integer(metadata, ["mtu", :mtu]),
          duplex:
            get_string(update, ["duplex", :duplex]) || get_string(metadata, ["duplex", :duplex]),
          metadata: metadata,
          available_metrics: get_metrics_list(update, ["available_metrics", :available_metrics]),
          created_at: DateTime.truncate(DateTime.utc_now(), :microsecond)
        },
        Interface.initial_oper_status_timestamps(if_oper_status, timestamp)
      )

    if record.device_id && record.interface_uid do
      record
    end
  end

  def normalize_interface(_update), do: nil

  defp maybe_put_inferred_ip_cidrs(metadata, []), do: metadata

  defp maybe_put_inferred_ip_cidrs(metadata, known_cidrs) when is_map(metadata) do
    if Map.has_key?(metadata, "ip_cidrs") or Map.has_key?(metadata, :ip_cidrs) do
      metadata
    else
      Map.put(metadata, "ip_cidrs", Enum.join(known_cidrs, ","))
    end
  end

  defp sanitize_interface_metadata(metadata, update) when is_map(metadata) do
    source =
      get_string(update, ["source", :source]) ||
        get_string(metadata, ["source", :source])

    case source do
      "unifi-api" -> metadata
      _ -> Map.drop(metadata, @unifi_interface_metadata_keys)
    end
  end

  @doc false
  def normalize_topology(update) when is_map(update) do
    context = topology_normalization_context(update)
    neighbors = topology_neighbor_fields(update, context)
    metadata = build_topology_metadata(context)

    %{
      timestamp: context.timestamp,
      agent_id: get_string(update, ["agent_id", :agent_id]),
      gateway_id: get_string(update, ["gateway_id", :gateway_id]),
      partition: get_string(update, ["partition", :partition]) || "default",
      protocol: context.protocol_value,
      local_device_ip: get_string(update, ["local_device_ip", :local_device_ip]),
      local_device_id:
        get_string(update, ["local_device_id", :local_device_id]) ||
          get_string(context.source_endpoint, ["device_id", :device_id]),
      local_if_index: get_integer(update, ["local_if_index", :local_if_index]),
      local_if_name:
        get_string(update, ["local_if_name", :local_if_name]) ||
          get_string(context.source_endpoint, ["if_name", :if_name]),
      neighbor_device_id: neighbors.neighbor_device_id,
      neighbor_chassis_id: neighbors.neighbor_chassis_id,
      neighbor_port_id: neighbors.neighbor_port_id,
      neighbor_port_descr: neighbors.neighbor_port_descr,
      neighbor_system_name: neighbors.neighbor_system_name,
      neighbor_mgmt_addr: neighbors.neighbor_mgmt_addr,
      metadata: metadata,
      created_at: DateTime.truncate(DateTime.utc_now(), :microsecond)
    }
  end

  def normalize_topology(_update), do: nil

  defp topology_normalization_context(update) do
    metadata = get_map(update, ["metadata", :metadata])
    observation = extract_topology_observation(update, metadata)
    source_endpoint = get_map(observation, ["source_endpoint", :source_endpoint])
    target_endpoint = get_map(observation, ["target_endpoint", :target_endpoint])
    neighbor_identity = get_map(update, ["neighbor_identity", :neighbor_identity])
    {fallback_tier, fallback_score, fallback_reason} = score_topology_confidence(update, metadata)
    protocol_value = topology_protocol_value(update, observation)
    protocol = normalize_topology_protocol(protocol_value)
    source = normalize_topology_source(Map.get(metadata, "source"))
    observation_evidence_class = topology_observation_evidence_class(observation, metadata)

    {explicit_tier, explicit_score, explicit_reason} =
      explicit_topology_confidence(update, observation, metadata)

    tier = explicit_tier || fallback_tier
    score = explicit_score || fallback_score
    reason = explicit_reason || fallback_reason

    evidence_class =
      classify_topology_evidence_class(
        protocol,
        source,
        reason,
        metadata,
        observation_evidence_class
      )

    relation_family =
      preferred_topology_relation_family(observation, metadata) ||
        protocol_topology_relation_family(protocol, source, reason, evidence_class) ||
        default_topology_relation_family(protocol, source, reason, evidence_class)

    %{
      timestamp: parse_timestamp(get_value(update, ["timestamp", :timestamp])),
      metadata: metadata,
      observation: observation,
      source_endpoint: source_endpoint,
      target_endpoint: target_endpoint,
      neighbor_identity: neighbor_identity,
      tier:
        get_string(observation, ["confidence_tier", :confidence_tier]) ||
          metadata_value(metadata, "observation_confidence_tier") ||
          tier,
      score: score,
      reason: reason,
      protocol_value: protocol_value,
      evidence_class: evidence_class,
      relation_family: relation_family
    }
  end

  defp explicit_topology_confidence(update, observation, metadata) do
    explicit_tier =
      get_string(update, ["confidence_tier", :confidence_tier]) ||
        get_string(observation, ["confidence_tier", :confidence_tier]) ||
        metadata_value(metadata, "observation_confidence_tier") ||
        metadata_value(metadata, "confidence_tier")

    explicit_score =
      get_integer(update, ["confidence_score", :confidence_score]) ||
        get_integer(observation, ["confidence_score", :confidence_score]) ||
        get_integer(metadata, ["observation_confidence_score", :observation_confidence_score]) ||
        get_integer(metadata, ["confidence_score", :confidence_score])

    explicit_reason =
      get_string(update, ["confidence_reason", :confidence_reason]) ||
        get_string(observation, ["confidence_reason", :confidence_reason]) ||
        metadata_value(metadata, "observation_confidence_reason") ||
        metadata_value(metadata, "confidence_reason")

    {explicit_tier, explicit_score, explicit_reason}
  end

  defp topology_protocol_value(update, observation) do
    get_string(update, ["protocol", :protocol]) ||
      get_string(observation, ["source_protocol", :source_protocol]) ||
      "unknown"
  end

  defp topology_observation_evidence_class(observation, metadata) do
    get_string(observation, ["evidence_class", :evidence_class]) ||
      metadata_value(metadata, "observation_evidence_class")
  end

  defp topology_neighbor_fields(update, context) do
    %{
      neighbor_mgmt_addr: topology_neighbor_value(update, context, :neighbor_mgmt_addr),
      neighbor_device_id: topology_neighbor_value(update, context, :neighbor_device_id),
      neighbor_chassis_id: topology_neighbor_value(update, context, :neighbor_chassis_id),
      neighbor_port_id: topology_neighbor_value(update, context, :neighbor_port_id),
      neighbor_port_descr: topology_neighbor_value(update, context, :neighbor_port_descr),
      neighbor_system_name: topology_neighbor_value(update, context, :neighbor_system_name)
    }
  end

  defp topology_neighbor_value(update, context, field) do
    candidate_paths =
      case field do
        :neighbor_mgmt_addr ->
          [
            {update, ["neighbor_mgmt_addr", :neighbor_mgmt_addr]},
            {context.neighbor_identity, ["management_ip", :management_ip, "neighbor_mgmt_addr"]},
            {context.target_endpoint, ["ip", :ip]}
          ]

        :neighbor_device_id ->
          [
            {update, ["neighbor_device_id", :neighbor_device_id]},
            {context.neighbor_identity, ["device_id", :device_id]},
            {context.target_endpoint, ["device_id", :device_id]}
          ]

        :neighbor_chassis_id ->
          [
            {update, ["neighbor_chassis_id", :neighbor_chassis_id]},
            {context.neighbor_identity, ["chassis_id", :chassis_id]},
            {context.target_endpoint, ["mac", :mac]}
          ]

        :neighbor_port_id ->
          [
            {update, ["neighbor_port_id", :neighbor_port_id]},
            {context.neighbor_identity, ["port_id", :port_id]},
            {context.target_endpoint, ["port_id", :port_id]}
          ]

        :neighbor_port_descr ->
          [
            {update, ["neighbor_port_descr", :neighbor_port_descr]},
            {context.neighbor_identity, ["port_descr", :port_descr]}
          ]

        :neighbor_system_name ->
          [
            {update, ["neighbor_system_name", :neighbor_system_name]},
            {context.neighbor_identity, ["system_name", :system_name]}
          ]
      end

    Enum.find_value(candidate_paths, fn {source, keys} -> get_string(source, keys) end)
  end

  defp build_topology_metadata(context) do
    context.metadata
    |> Map.put("confidence_tier", context.tier)
    |> Map.put("confidence_score", context.score)
    |> Map.put("confidence_reason", context.reason)
    |> Map.put("evidence_class", context.evidence_class)
    |> Map.put("relation_family", context.relation_family)
    |> maybe_put_topology_observation_metadata(
      context.observation,
      context.source_endpoint,
      context.target_endpoint
    )
    |> maybe_put_neighbor_identity(context.neighbor_identity)
  end

  defp extract_topology_observation(update, metadata) do
    if topology_v2_contract_consumption_enabled?() do
      explicit =
        update
        |> get_map(["observation", :observation])
        |> normalize_topology_observation_map()

      if map_size(explicit) > 0 do
        explicit
      else
        metadata
        |> metadata_value("observation_v2_json")
        |> decode_topology_observation_json()
      end
    else
      %{}
    end
  end

  defp normalize_topology_observation_map(map) when is_map(map), do: map

  defp decode_topology_observation_json(nil), do: %{}
  defp decode_topology_observation_json(""), do: %{}

  defp decode_topology_observation_json(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, decoded} when is_map(decoded) -> decoded
      _ -> %{}
    end
  end

  defp topology_v2_contract_consumption_enabled? do
    Application.get_env(:serviceradar_core, :topology_v2_contract_consumption_enabled, true) ==
      true
  end

  defp score_topology_confidence(update, metadata) do
    protocol = normalize_topology_protocol(get_string(update, ["protocol", :protocol]))
    source = normalize_topology_source(Map.get(metadata, "source"))
    has_neighbor_id = has_neighbor_identifier?(update)
    has_neighbor_ip = present?(get_string(update, ["neighbor_mgmt_addr", :neighbor_mgmt_addr]))
    has_neighbor_port = has_neighbor_port?(update)
    has_canonical_neighbor_device_id = has_canonical_neighbor_device_id?(update)

    topology_protocol_confidence(protocol) ||
      indirect_topology_confidence(
        source,
        has_neighbor_id,
        has_neighbor_port,
        has_neighbor_ip,
        has_canonical_neighbor_device_id
      )
  end

  defp topology_protocol_confidence("lldp"), do: {"high", 95, "direct_lldp_neighbor"}
  defp topology_protocol_confidence("cdp"), do: {"high", 95, "direct_cdp_neighbor"}
  defp topology_protocol_confidence(_), do: nil

  defp indirect_topology_confidence(
         "unifi-api",
         true,
         true,
         true,
         _has_canonical_neighbor_device_id
       ),
       do: {"medium", 78, "bridge_uplink_with_neighbor_ip"}

  defp indirect_topology_confidence(
         "unifi-api",
         true,
         true,
         false,
         _has_canonical_neighbor_device_id
       ),
       do: {"medium", 72, "bridge_uplink_without_neighbor_ip"}

  defp indirect_topology_confidence(
         _source,
         true,
         true,
         _has_neighbor_ip,
         _has_canonical_neighbor_device_id
       ),
       do: {"medium", 66, "port_neighbor_inference"}

  defp indirect_topology_confidence(source, true, false, true, true)
       when source in ["snmp-arp-fdb", "snmp-arp-only", "unifi-api"] do
    {"medium", 62, "managed_neighbor_identifier"}
  end

  defp indirect_topology_confidence(
         _source,
         true,
         false,
         _has_neighbor_ip,
         _has_canonical_neighbor_device_id
       ),
       do: {"low", 40, "single_identifier_inference"}

  defp indirect_topology_confidence(
         _source,
         false,
         _has_neighbor_port,
         _has_neighbor_ip,
         _has_canonical_neighbor_device_id
       ),
       do: {"low", 20, "insufficient_neighbor_evidence"}

  defp has_canonical_neighbor_device_id?(update) when is_map(update) do
    neighbor_identity = get_map(update, ["neighbor_identity", :neighbor_identity])

    candidate =
      get_string(update, ["neighbor_device_id", :neighbor_device_id]) ||
        get_string(neighbor_identity, ["device_id", :device_id])

    case normalize_string(candidate) do
      value when is_binary(value) -> String.starts_with?(value, "sr:")
      _ -> false
    end
  end

  defp normalize_topology_protocol(nil), do: "unknown"

  defp normalize_topology_protocol(protocol) do
    protocol
    |> to_string()
    |> String.trim()
    |> String.downcase()
  end

  defp normalize_topology_source(nil), do: ""

  defp normalize_topology_source(source) do
    source
    |> to_string()
    |> String.trim()
    |> String.downcase()
  end

  defp classify_topology_evidence_class(protocol, source, reason, metadata, observation_class) do
    preferred_topology_evidence_class(observation_class, metadata) ||
      protocol_topology_evidence_class(protocol, source, reason) ||
      default_topology_evidence_class(protocol) ||
      "inferred-segment"
  end

  defp preferred_topology_evidence_class(observation_class, metadata) do
    [observation_class, metadata_value(metadata, "evidence_class")]
    |> Enum.map(&normalize_topology_evidence_class/1)
    |> Enum.find(&(&1 in @topology_evidence_classes))
  end

  defp protocol_topology_evidence_class("unifi-api", source, _reason) do
    cond do
      String.contains?(source, "wireless-client") -> "endpoint-attachment"
      String.contains?(source, "port-table") -> "inferred-segment"
      true -> "direct-physical"
    end
  end

  defp protocol_topology_evidence_class(protocol, source, "single_identifier_inference")
       when protocol == "snmp-l2" or source == "snmp-arp-fdb", do: "observed-only"

  defp protocol_topology_evidence_class(protocol, source, _reason)
       when protocol == "snmp-l2" or source == "snmp-arp-fdb",
       do: "inferred-segment"

  defp protocol_topology_evidence_class("wireguard-derived", _source, _reason),
    do: "direct-logical"

  defp protocol_topology_evidence_class(protocol, source, _reason)
       when protocol in ["proxmox", "proxmox-api", "vmware", "esxi", "hyperv", "kvm"] or
              source in ["proxmox", "proxmox-api", "vmware", "esxi", "hyperv", "kvm"],
       do: "hosted-virtual"

  defp protocol_topology_evidence_class(_protocol, _source, _reason), do: nil

  defp default_topology_evidence_class(protocol) when protocol in ["lldp", "cdp", "unifi-api"],
    do: "direct-physical"

  defp default_topology_evidence_class("wireguard-derived"), do: "direct-logical"

  defp default_topology_evidence_class(_protocol), do: nil

  defp preferred_topology_relation_family(observation, metadata) do
    [
      get_string(observation, ["relation_family", :relation_family]),
      metadata_value(metadata, "relation_family")
    ]
    |> Enum.map(&normalize_topology_relation_family/1)
    |> Enum.find(&(&1 in @topology_relation_families))
  end

  defp protocol_topology_relation_family("unifi-api", source, _reason, _evidence_class) do
    if String.contains?(source, "port-table"), do: "ATTACHED_TO"
  end

  defp protocol_topology_relation_family(_protocol, _source, _reason, "direct-physical"),
    do: "CONNECTS_TO"

  defp protocol_topology_relation_family(_protocol, _source, _reason, "direct-logical"),
    do: "LOGICAL_PEER"

  defp protocol_topology_relation_family(_protocol, _source, _reason, "hosted-virtual"),
    do: "HOSTED_ON"

  defp protocol_topology_relation_family(
         protocol,
         source,
         "single_identifier_inference",
         evidence_class
       )
       when evidence_class in ["observed-only", "inferred-segment"] and
              (protocol == "snmp-l2" or source == "snmp-arp-fdb"),
       do: "OBSERVED_TO"

  defp protocol_topology_relation_family(_protocol, _source, _reason, _evidence_class), do: nil

  defp default_topology_relation_family(_protocol, _source, _reason, "direct-physical"),
    do: "CONNECTS_TO"

  defp default_topology_relation_family(_protocol, _source, _reason, "direct-logical"),
    do: "LOGICAL_PEER"

  defp default_topology_relation_family(_protocol, _source, _reason, "hosted-virtual"),
    do: "HOSTED_ON"

  defp default_topology_relation_family(_protocol, _source, _reason, "observed-only"),
    do: "OBSERVED_TO"

  defp default_topology_relation_family(
         protocol,
         source,
         "single_identifier_inference",
         "inferred-segment"
       )
       when protocol == "snmp-l2" or source == "snmp-arp-fdb", do: "OBSERVED_TO"

  defp default_topology_relation_family(
         _protocol,
         _source,
         "single_identifier_inference",
         "inferred-segment"
       ), do: nil

  defp default_topology_relation_family(_protocol, _source, _reason, "inferred-segment"),
    do: "INFERRED_TO"

  defp default_topology_relation_family(_protocol, _source, _reason, _), do: "OBSERVED_TO"

  defp normalize_topology_evidence_class(nil), do: nil

  defp normalize_topology_evidence_class(value) do
    case normalize_string(value) do
      "direct" -> "direct-physical"
      "inferred" -> "inferred-segment"
      "endpoint-attachment" -> "endpoint-attachment"
      other -> other
    end
  end

  defp normalize_topology_relation_family(nil), do: nil

  defp normalize_topology_relation_family(value) do
    case value |> to_string() |> String.trim() do
      "" -> nil
      family -> String.upcase(family)
    end
  end

  defp maybe_put_topology_observation_metadata(
         metadata,
         observation,
         source_endpoint,
         target_endpoint
       )
       when is_map(metadata) do
    metadata
    |> maybe_put_metadata_value(
      "observation_contract_version",
      get_string(observation, ["contract_version", :contract_version])
    )
    |> maybe_put_metadata_value(
      "observation_source_adapter",
      get_string(observation, ["source_adapter", :source_adapter])
    )
    |> maybe_put_metadata_value(
      "source_local_uid",
      get_string(source_endpoint, ["uid", :uid])
    )
    |> maybe_put_metadata_value(
      "source_target_uid",
      get_string(target_endpoint, ["uid", :uid])
    )
  end

  defp maybe_put_metadata_value(metadata, _key, value) when value in [nil, ""], do: metadata
  defp maybe_put_metadata_value(metadata, key, value), do: Map.put(metadata, key, value)

  defp ensure_map(map) when is_map(map), do: map
  defp ensure_map(_), do: %{}

  defp maybe_put_neighbor_identity(metadata, map) when is_map(map) and map_size(map) > 0 do
    Map.put(metadata, "neighbor_identity", map)
  end

  defp maybe_put_neighbor_identity(metadata, _value), do: metadata

  defp has_neighbor_identifier?(update) do
    present?(get_string(update, ["neighbor_device_id", :neighbor_device_id])) ||
      present?(get_string(update, ["neighbor_chassis_id", :neighbor_chassis_id])) ||
      present?(get_string(update, ["neighbor_system_name", :neighbor_system_name])) ||
      present?(get_string(update, ["neighbor_mgmt_addr", :neighbor_mgmt_addr]))
  end

  defp has_neighbor_port?(update) do
    present?(get_string(update, ["neighbor_port_id", :neighbor_port_id])) ||
      present?(get_string(update, ["neighbor_port_descr", :neighbor_port_descr]))
  end

  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(_value), do: false

  defp build_interface_uid(nil, if_name, if_descr) do
    cond do
      is_binary(if_name) and String.trim(if_name) != "" -> "ifname:#{String.trim(if_name)}"
      is_binary(if_descr) and String.trim(if_descr) != "" -> "ifdescr:#{String.trim(if_descr)}"
      true -> nil
    end
  end

  defp build_interface_uid(if_index, _if_name, _if_descr) when is_integer(if_index) do
    "ifindex:#{if_index}"
  end

  # IF-MIB reports a guest TAP or veth as Ethernet. Keep that media
  # type but never promote the guest port to a physical NIC.
  defp classify_if_type(if_type, if_name) do
    case interface_media(if_type, if_name) do
      {media, kind} when kind in [nil, "physical"] ->
        if Interface.guest_port_name?(if_name), do: {media, "virtual"}, else: {media, kind}

      other ->
        other
    end
  end

  defp interface_media(nil, if_name) do
    case classify_if_name(if_name) do
      nil -> {nil, nil}
      kind -> {nil, kind}
    end
  end

  defp interface_media(if_type, if_name) when is_integer(if_type) do
    case interface_type_map(if_type) do
      {name, kind} -> {name, kind}
      nil -> {nil, classify_if_name(if_name)}
    end
  end

  @interface_type_map %{
    1 => {"other", "unknown"},
    6 => {"ethernetCsmacd", "physical"},
    24 => {"softwareLoopback", "loopback"},
    53 => {"propVirtual", "virtual"},
    62 => {"fastEthernet", "physical"},
    69 => {"fastEthernetFx", "physical"},
    71 => {"ieee80211", "wireless"},
    117 => {"gigabitEthernet", "physical"},
    131 => {"tunnel", "tunnel"},
    135 => {"l2vlan", "virtual"},
    136 => {"l3ipvlan", "virtual"},
    161 => {"ieee8023adLag", "aggregate"},
    166 => {"mplsTunnel", "tunnel"},
    209 => {"bridge", "bridge"}
  }

  defp interface_type_map(if_type) do
    Map.get(@interface_type_map, if_type)
  end

  defp classify_if_name(nil), do: nil

  @interface_name_prefixes [
    {"lo", "loopback"},
    {"br", "bridge"},
    {"vlan", "virtual"},
    {"tun", "tunnel"},
    {"wg", "tunnel"},
    {"docker", "virtual"},
    {"veth", "virtual"}
  ]

  defp classify_if_name(if_name) when is_binary(if_name) do
    name = String.downcase(String.trim(if_name))
    interface_kind_for_name(name)
  end

  defp interface_kind_for_name(""), do: nil

  defp interface_kind_for_name(name) do
    Enum.find_value(@interface_name_prefixes, fn {prefix, kind} ->
      if String.starts_with?(name, prefix), do: kind
    end)
  end

  defp public_topology_record(record), do: Map.drop(record, [:mapper_order, :resolved_fields])

  defp normalized_topology_key(record) do
    record |> normalize_topology_link_key() |> topology_link_identity_key()
  end

  defp last_topology_records(records) do
    records |> Enum.reverse() |> Enum.uniq_by(&normalized_topology_key/1) |> Enum.reverse()
  end

  defp insert_bulk(records, resource, actor, label) do
    {prepared_records, opts} = prepare_bulk_records(records, resource, actor)
    action = if resource == Interface, do: :observe_mapper, else: :create

    prepared_records
    |> Ash.bulk_create(resource, action, opts)
    |> handle_bulk_result(prepared_records, label)
  end

  defp prepare_bulk_records(records, Interface, actor) do
    filtered = Enum.reject(records, &missing_interface_identity?/1)
    log_filtered_interfaces(records, filtered)

    deduped = dedupe_by_interface(filtered)

    log_deduped_interfaces(filtered, deduped)

    # Upsert identity and fields live on Interface's :observe_mapper action so
    # oper-status transitions stay atomic and sync/interfaces.ex keeps its own
    # disjoint upsert_fields list.
    {deduped,
     [
       actor: actor,
       return_errors?: true,
       return_records?: true,
       stop_on_error?: false
     ]}
  end

  defp prepare_bulk_records(records, TopologyLink, actor) do
    # The mapper re-inserts the entire topology every ~5 minutes. Without an upsert
    # this appends duplicate rows forever (the 1.5M-row bloat). Normalize the
    # logical-key columns to their non-nil DB defaults, collapse in-batch dups
    # (last-wins), and upsert against the :logical_key identity.
    {Enum.map(records, &normalize_topology_link_key/1),
     [
       actor: actor,
       return_errors?: true,
       stop_on_error?: false,
       upsert?: true,
       upsert_identity: :logical_key,
       upsert_fields: [
         :timestamp,
         :created_at,
         :metadata,
         :local_device_ip,
         :local_if_name,
         :neighbor_port_descr,
         :neighbor_system_name,
         :neighbor_mgmt_addr,
         :gateway_id,
         :agent_id
       ]
     ]}
  end

  defp prepare_bulk_records(records, _resource, actor) do
    {records,
     [
       actor: actor,
       return_errors?: true,
       stop_on_error?: false
     ]}
  end

  # Coalesce the logical-key columns to the resource's NOT NULL defaults so the
  # in-batch dedup key and the upsert ON CONFLICT inference both line up with the
  # plain-column unique index.
  defp normalize_topology_link_key(record) when is_map(record) do
    record
    |> Map.put(
      :local_device_id,
      blank_to_empty(get_record_value(record, :local_device_id, "local_device_id"))
    )
    |> Map.put(
      :neighbor_device_id,
      blank_to_empty(get_record_value(record, :neighbor_device_id, "neighbor_device_id"))
    )
    |> Map.put(
      :local_if_index,
      nil_to_zero(get_record_value(record, :local_if_index, "local_if_index"))
    )
    |> Map.put(
      :neighbor_port_id,
      blank_to_empty(get_record_value(record, :neighbor_port_id, "neighbor_port_id"))
    )
    |> Map.put(:protocol, blank_to_empty(get_record_value(record, :protocol, "protocol")))
    |> Map.put(
      :neighbor_chassis_id,
      blank_to_empty(get_record_value(record, :neighbor_chassis_id, "neighbor_chassis_id"))
    )
  end

  defp topology_link_identity_key(record) when is_map(record) do
    {
      Map.get(record, :local_device_id),
      Map.get(record, :neighbor_device_id),
      Map.get(record, :local_if_index),
      Map.get(record, :neighbor_port_id),
      Map.get(record, :protocol),
      Map.get(record, :neighbor_chassis_id)
    }
  end

  defp blank_to_empty(nil), do: ""
  defp blank_to_empty(value) when is_binary(value), do: value
  defp blank_to_empty(value), do: to_string(value)

  defp nil_to_zero(nil), do: 0
  defp nil_to_zero(value) when is_integer(value), do: value

  # Drop the raw topology records whose prepared (normalized) counterparts were
  # rejected by the bulk insert, keyed by the logical-key identity. Records for
  # unattributable errors ({nil, error} pairs) cannot be filtered and stay in
  # the surviving set, which is safe because the graph upserts are idempotent.
  defp reject_rejected_topology_records(records, []), do: records

  defp reject_rejected_topology_records(records, rejected) do
    rejected_keys =
      rejected
      |> Enum.reject(fn {record, _error} -> is_nil(record) end)
      |> MapSet.new(fn {record, _error} -> topology_link_identity_key(record) end)

    Enum.reject(records, fn record ->
      MapSet.member?(rejected_keys, normalized_topology_key(record))
    end)
  end

  # Public for tests; see handle_bulk_result/3.
  @doc false
  def emit_topology_ingest_rejections([]), do: :ok

  def emit_topology_ingest_rejections(rejected) when is_list(rejected) do
    rejected
    |> Enum.group_by(&topology_rejection_group/1)
    |> Enum.each(fn {{reason, protocol, agent_id}, group} ->
      :telemetry.execute(
        [:serviceradar, :mapper_topology, :ingest_rejected],
        %{count: length(group)},
        %{reason: reason, protocol: protocol, agent_id: agent_id}
      )
    end)
  end

  defp topology_rejection_group({record, error}) do
    {
      topology_rejection_reason(error),
      topology_rejection_field(record, :protocol, "protocol"),
      topology_rejection_field(record, :agent_id, "agent_id")
    }
  end

  defp topology_rejection_field(record, atom_key, string_key) when is_map(record) do
    case get_record_value(record, atom_key, string_key) do
      value when is_binary(value) and value != "" -> value
      _ -> "unknown"
    end
  end

  defp topology_rejection_field(_record, _atom_key, _string_key), do: "unknown"

  defp topology_rejection_reason(%Ash.Error.Changes.Required{field: field}),
    do: "required:#{field}"

  defp topology_rejection_reason(%InvalidAttribute{field: field}),
    do: "invalid_attribute:#{field}"

  defp topology_rejection_reason(%{errors: [error | _]}), do: topology_rejection_reason(error)

  defp topology_rejection_reason(%struct{}) do
    struct |> Module.split() |> List.last() |> Macro.underscore()
  end

  defp topology_rejection_reason(_error), do: "unknown"

  @bulk_rejection_log_samples 3

  # Per-record failure isolation: a partial bulk-create success MUST NOT abort
  # the pipeline. Return the accepted records plus {record, error} rejection
  # pairs so callers can isolate rejections. Acceptance alone does not prove
  # persistence (see filter_persisted_interfaces/2). Only a total failure returns
  # {:error, errors}. Public for tests: partial failures cannot be induced
  # through the JSON ingest path once validation accepts real payload shapes.
  @doc false
  def handle_bulk_result(%Ash.BulkResult{status: :success}, prepared_records, _label) do
    {:ok, %{accepted: prepared_records, rejected: []}}
  end

  def handle_bulk_result(
        %Ash.BulkResult{status: :partial_success, errors: errors},
        prepared_records,
        label
      ) do
    if timescaledb_pkey_violations?(errors) do
      Logger.debug(
        "Mapper #{label}: skipped #{length(List.wrap(errors))} duplicate(s) (TimescaleDB constraint)"
      )

      {:ok, %{accepted: prepared_records, rejected: []}}
    else
      {accepted, rejected} = split_bulk_rejections(prepared_records, errors)

      Logger.error(
        "Mapper #{label} ingestion rejected #{length(rejected)} of " <>
          "#{length(prepared_records)} record(s); continuing with #{length(accepted)}; " <>
          "sample errors: #{inspect(sample_bulk_error_messages(rejected))}"
      )

      {:ok, %{accepted: accepted, rejected: rejected}}
    end
  end

  def handle_bulk_result(%Ash.BulkResult{status: :error, errors: errors}, prepared_records, label) do
    # Check if all errors are TimescaleDB chunk-prefixed constraint violations
    # These occur because TimescaleDB prefixes constraint names with chunk IDs
    # (e.g., "1_2_discovered_interfaces_pkey" instead of "discovered_interfaces_pkey")
    if timescaledb_pkey_violations?(errors) do
      Logger.debug(
        "Mapper #{label}: skipped #{length(List.wrap(errors))} duplicate(s) (TimescaleDB constraint)"
      )

      {:ok, %{accepted: prepared_records, rejected: []}}
    else
      Logger.warning("Mapper #{label} ingestion failed: #{inspect(errors)}")
      {:error, errors}
    end
  end

  # Ash tags each per-record bulk error with the record's index as the head of
  # the error path. Partition the prepared batch into accepted records and
  # {record, error} rejection pairs. Errors that cannot be attributed to an
  # index become {nil, error} pairs and leave the batch unfiltered for those
  # records, which is safe because the downstream graph upserts are idempotent.
  defp split_bulk_rejections(prepared_records, errors) do
    {indexed, unattributed} =
      errors
      |> List.wrap()
      |> Enum.split_with(&indexed_bulk_error?/1)

    errors_by_index = Map.new(indexed, fn %{path: [index | _]} = error -> {index, error} end)

    {accepted, rejected} =
      prepared_records
      |> Enum.with_index()
      |> Enum.reduce({[], []}, fn {record, index}, {accepted, rejected} ->
        case errors_by_index do
          %{^index => error} -> {accepted, [{record, error} | rejected]}
          _ -> {[record | accepted], rejected}
        end
      end)

    unattributed_pairs = Enum.map(unattributed, fn error -> {nil, error} end)

    {Enum.reverse(accepted), Enum.reverse(rejected, unattributed_pairs)}
  end

  defp indexed_bulk_error?(%{path: [index | _]}) when is_integer(index), do: true
  defp indexed_bulk_error?(_error), do: false

  defp sample_bulk_error_messages(rejected) do
    rejected
    |> Enum.take(@bulk_rejection_log_samples)
    |> Enum.map(fn {_record, error} -> bulk_error_message(error) end)
  end

  defp bulk_error_message(error) when is_exception(error), do: Exception.message(error)
  defp bulk_error_message(error), do: inspect(error)

  defp missing_interface_identity?(record) do
    is_nil(get_record_value(record, :device_id, "device_id")) or
      is_nil(get_record_value(record, :interface_uid, "interface_uid"))
  end

  defp log_filtered_interfaces(records, filtered) do
    if length(filtered) != length(records) do
      Logger.debug(
        "Mapper interfaces batch dropped #{length(records) - length(filtered)} record(s) missing identity fields"
      )
    end
  end

  defp log_deduped_interfaces(filtered, deduped) do
    if length(deduped) != length(filtered) do
      Logger.debug(
        "Mapper interfaces batch contained duplicates, deduped #{length(filtered) - length(deduped)} record(s)"
      )
    end
  end

  # Check if errors are all TimescaleDB chunk-prefixed primary key constraint violations.
  # TimescaleDB creates chunk-specific constraint names like "1_2_discovered_interfaces_pkey"
  # which Ash/Ecto can't match to the base constraint "discovered_interfaces_pkey".
  defp timescaledb_pkey_violations?(errors) when is_list(errors) do
    Enum.all?(errors, &timescaledb_pkey_violation?/1)
  end

  defp timescaledb_pkey_violations?(_), do: false

  defp timescaledb_pkey_violation?(%Unknown{errors: nested_errors}) do
    Enum.all?(nested_errors, &timescaledb_pkey_violation?/1)
  end

  defp timescaledb_pkey_violation?(%Ash.Error.Unknown.UnknownError{error: error_msg})
       when is_binary(error_msg) do
    # Match patterns like "1_2_discovered_interfaces_pkey" or "1_3_topology_links_pkey"
    String.contains?(error_msg, "unique_constraint") and
      Regex.match?(~r/\d+_\d+_\w+_pkey/, error_msg)
  end

  defp timescaledb_pkey_violation?(_), do: false

  defp get_record_value(record, atom_key, string_key) when is_map(record) do
    Map.get(record, atom_key) || Map.get(record, string_key)
  end

  defp dedupe_by_interface(records) do
    records
    |> Enum.group_by(fn record ->
      {
        get_record_value(record, :device_id, "device_id"),
        get_record_value(record, :interface_uid, "interface_uid")
      }
    end)
    |> Enum.map(fn {_key, grouped} -> newest_record(grouped) end)
  end

  defp newest_record([record]), do: record

  defp newest_record(records) do
    Enum.max_by(records, &record_timestamp/1, fn -> List.first(records) end)
  end

  defp record_timestamp(record) do
    case get_record_value(record, :timestamp, "timestamp") do
      %DateTime{} = timestamp -> timestamp
      _ -> DateTime.from_unix!(0)
    end
  end

  @spec record_job_run_status(map()) :: :ok
  def record_job_run_status(status) when is_map(status) do
    actor = SystemActor.system(:mapper_job_status)

    with {:ok, report} <- parse_run_status_message(status),
         {:ok, uuid} <- Ecto.UUID.cast(report.job_id),
         {:ok, job} <- Ash.get(MapperJob, uuid, actor: actor),
         true <- authorized_run_status_job?(job, report) do
      apply_job_run_status(job, report, actor)
    else
      _ -> :ok
    end
  end

  def record_job_run_status(_status), do: :ok

  @doc false
  def parse_run_status_message(status) when is_map(status) do
    with {:ok, payload} <- decode_status_message(get_value(status, [:message, "message"])),
         job_id when is_binary(job_id) <-
           get_string(payload, ["mapper_job_id", :mapper_job_id]),
         trigger_source =
           payload
           |> get_string(["trigger_source", :trigger_source])
           |> normalize_trigger_source(),
         {:ok, run_status} <-
           validate_run_status(parse_run_status(get_value(payload, ["status", :status]))) do
      completed_at =
        parse_optional_timestamp(get_value(payload, ["completed_at", :completed_at])) ||
          parse_optional_timestamp(get_value(status, [:timestamp, "timestamp"])) ||
          DateTime.truncate(DateTime.utc_now(), :second)

      interface_count =
        case get_integer(payload, ["interface_count", :interface_count]) do
          count when is_integer(count) and count >= 0 -> count
          _ -> 0
        end

      {:ok,
       %{
         job_id: job_id,
         discovery_id: get_string(payload, ["discovery_id", :discovery_id]),
         trigger_source: trigger_source,
         status: run_status,
         error: get_string(payload, ["error", :error]),
         interface_count: interface_count,
         completed_at: completed_at,
         agent_id: get_string(status, [:agent_id, "agent_id"]),
         partition: get_string(status, [:partition, "partition"]) || "default"
       }}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_run_status_message}
    end
  end

  def parse_run_status_message(_), do: {:error, :invalid_run_status_message}

  defp validate_run_status(nil), do: {:error, :invalid_run_status}
  defp validate_run_status(run_status), do: {:ok, run_status}

  @doc false
  def extract_job_run_summaries(updates, fallback_now \\ nil) when is_list(updates) do
    now = fallback_now || DateTime.truncate(DateTime.utc_now(), :second)

    updates
    |> Enum.reduce(%{}, fn update, acc ->
      meta = get_map(update, ["metadata", :metadata])

      case get_string(meta, ["mapper_job_id", :mapper_job_id]) do
        nil ->
          acc

        job_id ->
          trigger_source =
            meta
            |> get_string(["trigger_source", :trigger_source])
            |> normalize_trigger_source()

          sweep? = trigger_source == "sweep"

          run_error =
            if sweep?, do: nil, else: get_string(meta, ["mapper_run_error", :mapper_run_error])

          run_interface_count =
            case get_integer(meta, ["mapper_run_interface_count", :mapper_run_interface_count]) do
              count when not sweep? and is_integer(count) and count >= 0 -> count
              _ -> nil
            end

          update_ts = parse_optional_timestamp(get_value(update, ["timestamp", :timestamp]))

          Map.update(
            acc,
            job_id,
            %{
              count: 1,
              sweep_only?: sweep?,
              run_error: run_error,
              run_interface_count: run_interface_count,
              update_ts: update_ts
            },
            fn existing ->
              %{
                count: existing.count + 1,
                sweep_only?: existing.sweep_only? and sweep?,
                run_error: existing.run_error || run_error,
                run_interface_count: existing.run_interface_count || run_interface_count,
                update_ts: newest_optional_timestamp(existing.update_ts, update_ts)
              }
            end
          )
      end
    end)
    |> Map.new(fn {job_id, summary} ->
      {job_id, %{summary | update_ts: summary.update_ts || now}}
    end)
  end

  @doc false
  def stale_run?(nil, _candidate_ts), do: false
  def stale_run?(_last_run_at, nil), do: false

  def stale_run?(%DateTime{} = last_run_at, %DateTime{} = candidate_ts) do
    DateTime.before?(
      DateTime.truncate(candidate_ts, :second),
      DateTime.truncate(last_run_at, :second)
    )
  end

  defp decode_status_message(message) when is_binary(message) do
    case Jason.decode(message) do
      {:ok, decoded} when is_map(decoded) -> {:ok, decoded}
      _ -> {:error, :invalid_json}
    end
  end

  defp decode_status_message(message) when is_map(message), do: {:ok, message}
  defp decode_status_message(_), do: {:error, :invalid_message}

  defp authorized_run_status_job?(%MapperJob{} = job, report) do
    job_partition = normalize_optional_string(job.partition) || "default"
    status_partition = normalize_optional_string(report.partition) || "default"
    job_agent_id = normalize_optional_string(job.agent_id)
    status_agent_id = normalize_optional_string(report.agent_id)

    job_partition == status_partition and job_agent_id in [nil, status_agent_id]
  end

  defp apply_job_run_status(%MapperJob{} = job, report, actor) do
    do_apply_job_run_status(stale_run?(job.last_run_at, report.completed_at), job, report, actor)
  end

  defp do_apply_job_run_status(true, _job, _report, _actor), do: :ok

  defp do_apply_job_run_status(false, job, %{trigger_source: "sweep"} = report, actor) do
    update_job_record_run(job, %{last_run_at: report.completed_at}, actor)
  end

  defp do_apply_job_run_status(false, job, report, actor) do
    attrs = %{
      last_run_at: report.completed_at,
      last_run_status: report.status,
      last_run_interface_count: report.interface_count,
      last_run_error: if(report.status == :error, do: format_run_error(report.error))
    }

    update_job_record_run(job, attrs, actor)
  end

  defp record_job_runs(updates, opts) do
    run_context = build_run_context(opts)
    summaries = extract_job_run_summaries(updates, run_context.now)

    case map_size(summaries) do
      0 ->
        :ok

      _ ->
        Enum.each(summaries, fn {job_id, summary} ->
          record_job_run(job_id, summary, run_context)
        end)
    end
  rescue
    error ->
      Logger.warning("Mapper run status update failed: #{inspect(error)}")
      :ok
  end

  defp record_job_run(job_id, summary, run_context) do
    with {:ok, uuid} <- Ecto.UUID.cast(job_id),
         {:ok, job} <- Ash.get(MapperJob, uuid, actor: run_context.actor),
         false <- stale_run?(job.last_run_at, summary.update_ts) do
      attrs = build_job_run_attrs(job, job_id, summary, run_context)
      update_job_record_run(job, attrs, run_context.actor)
    else
      true ->
        :ok

      :error ->
        Logger.debug("Mapper job id is not a valid UUID for run update: #{inspect(job_id)}")

      {:error, reason} ->
        Logger.debug("Mapper job not found for run update: #{inspect(reason)}")
    end
  end

  @doc false
  def build_job_run_attrs(_job, _job_id, %{sweep_only?: true} = summary, _run_context) do
    %{last_run_at: summary.update_ts}
  end

  @doc false
  def build_job_run_attrs(job, job_id, summary, run_context) do
    {effective_status, effective_error} =
      cond do
        summary.run_error != nil ->
          {:error, summary.run_error}

        run_context.status == :error ->
          {:error, format_run_error(run_context.error)}

        true ->
          {:success, nil}
      end

    case run_context.source_kind do
      :interfaces ->
        count =
          cond do
            run_context.override_interface_count != nil ->
              run_context.override_interface_count

            prefer_accepted_count?(run_context, job_id) ->
              Map.get(run_context.accepted_counts, job_id, 0)

            summary.run_interface_count != nil ->
              summary.run_interface_count

            true ->
              Map.get(run_context.accepted_counts, job_id, 0)
          end

        %{
          last_run_at: summary.update_ts,
          last_run_status: effective_status,
          last_run_interface_count: count,
          last_run_error: if(effective_status == :error, do: effective_error)
        }

      kind when kind in [:devices, :topology] ->
        cond do
          effective_status == :error ->
            %{
              last_run_at: summary.update_ts,
              last_run_status: :error,
              last_run_error: effective_error
            }

          is_nil(job.last_run_status) and job.discovery_type in [:basic, :topology] ->
            %{
              last_run_at: summary.update_ts,
              last_run_status: :success,
              last_run_error: nil
            }

          true ->
            %{last_run_at: summary.update_ts}
        end
    end
  end

  defp update_job_record_run(job, attrs, actor) do
    job
    |> Ash.Changeset.for_update(:record_run, attrs)
    |> Ash.update(actor: actor)
    |> case do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.warning("Failed to record mapper run: #{inspect(reason)}")
    end
  end

  defp format_run_error(nil), do: nil
  defp format_run_error(value) when is_binary(value), do: normalize_optional_string(value)
  defp format_run_error(value), do: inspect(value)

  @doc false
  def build_run_context(opts) do
    %{
      now: DateTime.truncate(DateTime.utc_now(), :second),
      actor: SystemActor.system(:mapper_job_status),
      status: Keyword.get(opts, :status, :success),
      source_kind: Keyword.get(opts, :source_kind, :interfaces),
      error: Keyword.get(opts, :error),
      accepted_counts: Keyword.get(opts, :accepted_counts, %{}),
      override_interface_count: Keyword.get(opts, :override_interface_count),
      prefer_accepted_counts: Keyword.get(opts, :prefer_accepted_counts, false),
      prefer_accepted_count_jobs: Keyword.get(opts, :prefer_accepted_count_jobs, MapSet.new())
    }
  end

  defp prefer_accepted_count?(run_context, job_id) do
    Map.get(run_context, :prefer_accepted_counts, false) == true or
      MapSet.member?(Map.get(run_context, :prefer_accepted_count_jobs, MapSet.new()), job_id)
  end

  defp normalize_trigger_source(nil), do: nil

  defp normalize_trigger_source(value) when is_binary(value) do
    case normalize_optional_string(value) do
      nil -> nil
      trimmed -> String.downcase(trimmed)
    end
  end

  defp normalize_trigger_source(value) when is_atom(value) do
    value |> Atom.to_string() |> normalize_trigger_source()
  end

  defp normalize_trigger_source(_), do: nil

  defp parse_run_status(:success), do: :success
  defp parse_run_status(:error), do: :error

  defp parse_run_status(value) when is_binary(value) do
    case value |> String.trim() |> String.downcase() do
      "success" -> :success
      "error" -> :error
      _ -> nil
    end
  end

  defp parse_run_status(_), do: nil

  defp parse_optional_timestamp(%DateTime{} = timestamp) do
    DateTime.truncate(timestamp, :second)
  end

  defp parse_optional_timestamp(value) when is_binary(value) do
    case DateTime.from_iso8601(String.trim(value)) do
      {:ok, dt, _offset} -> DateTime.truncate(dt, :second)
      _ -> nil
    end
  end

  defp parse_optional_timestamp(_), do: nil

  defp newest_optional_timestamp(nil, ts), do: ts
  defp newest_optional_timestamp(ts, nil), do: ts

  defp newest_optional_timestamp(ts1, ts2) do
    if DateTime.before?(ts1, ts2), do: ts2, else: ts1
  end

  defp extract_job_counts(updates) do
    Enum.reduce(updates, %{}, fn update, acc ->
      meta = get_map(update, ["metadata", :metadata])

      case get_string(meta, ["mapper_job_id", :mapper_job_id]) do
        nil -> acc
        job_id -> Map.update(acc, job_id, 1, &(&1 + 1))
      end
    end)
  end

  defp get_value(update, keys) do
    Enum.find_value(keys, fn key -> Map.get(update, key) end)
  end

  defp get_string(update, keys) do
    case get_value(update, keys) do
      value when is_binary(value) ->
        normalize_optional_string(value)

      value when is_atom(value) and value in [nil, :null, :undefined, :unknown, :none] ->
        nil

      value when is_atom(value) and not is_nil(value) ->
        normalize_optional_string(Atom.to_string(value))

      _ ->
        nil
    end
  end

  defp normalize_optional_string(value) when is_binary(value) do
    trimmed = String.trim(value)

    if trimmed == "" or String.downcase(trimmed) in ["nil", "null", "undefined"] do
      nil
    else
      trimmed
    end
  end

  defp normalize_optional_string(_), do: nil

  defp get_integer(update, keys) do
    case get_value(update, keys) do
      value when is_integer(value) ->
        value

      value when is_float(value) ->
        trunc(value)

      value when is_binary(value) ->
        case Integer.parse(value) do
          {parsed, _} -> parsed
          :error -> nil
        end

      _ ->
        nil
    end
  end

  defp get_list(update, keys) do
    case get_value(update, keys) do
      value when is_list(value) -> value
      _ -> []
    end
  end

  defp get_map(update, keys) do
    case get_value(update, keys) do
      value when is_map(value) -> value
      _ -> %{}
    end
  end

  # Get available_metrics list, ensuring it's nil if empty/invalid
  defp get_metrics_list(update, keys) do
    case get_value(update, keys) do
      [_ | _] = value ->
        # Normalize each metric to ensure consistent key format. Drop entries
        # that cannot be normalized so we never persist nil array elements.
        case value |> Enum.map(&normalize_metric/1) |> Enum.reject(&is_nil/1) do
          [] -> nil
          normalized -> normalized
        end

      _ ->
        nil
    end
  end

  # Metric entries usually arrive as decoded maps, but some discovery sources
  # emit each entry as a JSON-encoded string. Decode those so the persisted
  # `available_metrics` column holds proper jsonb objects (preserving
  # supports_64bit/oid_64bit) rather than an array of JSON strings.
  defp normalize_metric(metric) when is_binary(metric) do
    case Jason.decode(metric) do
      {:ok, decoded} when is_map(decoded) -> normalize_metric(decoded)
      _ -> nil
    end
  end

  defp normalize_metric(metric) when is_map(metric) do
    %{
      "name" => get_string(metric, ["name", :name, "Name"]),
      "oid" => get_string(metric, ["oid", :oid, "OID"]),
      "data_type" => get_string(metric, ["data_type", :data_type, "DataType"]),
      "supports_64bit" =>
        get_boolean(metric, ["supports_64bit", :supports_64bit, "Supports64Bit"]),
      "oid_64bit" => get_string(metric, ["oid_64bit", :oid_64bit, "OID64Bit"]),
      "category" => get_string(metric, ["category", :category, "Category"]),
      "unit" => get_string(metric, ["unit", :unit, "Unit"])
    }
  end

  defp normalize_metric(_), do: nil

  defp get_boolean(update, keys) do
    case get_value(update, keys) do
      true -> true
      false -> false
      "true" -> true
      "false" -> false
      _ -> false
    end
  end

  defp parse_timestamp(nil), do: DateTime.truncate(DateTime.utc_now(), :microsecond)

  defp parse_timestamp(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _offset} -> DateTime.truncate(dt, :microsecond)
      _ -> DateTime.truncate(DateTime.utc_now(), :microsecond)
    end
  end

  defp parse_timestamp(%DateTime{} = timestamp) do
    DateTime.truncate(timestamp, :microsecond)
  end
end
