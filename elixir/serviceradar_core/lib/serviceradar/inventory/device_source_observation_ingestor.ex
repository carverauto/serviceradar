defmodule ServiceRadar.Inventory.DeviceSourceObservationIngestor do
  @moduledoc """
  Activates complete plugin snapshots and pre-resolved source collections.

  After reconciliation, the default activator excludes observations pinned to
  retained tombstones. It writes present observations, marks prior rows absent,
  and advances snapshot state in one transaction.

  If a device is missing, its identity changed, or its identifier points to
  another owner, the activator re-resolves the affected observations and retries
  the entire snapshot once. A second fence failure returns
  `{:error, :identity_fence_stale}` without changing snapshot or observation rows.
  """

  import Ecto.Query

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Ash.NotificationQueue
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceIdentifier
  alias ServiceRadar.Inventory.Identity.Fence
  alias ServiceRadar.Inventory.Identity.Resolver
  alias ServiceRadar.Inventory.Identity.SourceAuthorityGuard
  alias ServiceRadar.Inventory.Identity.SourceRetirement
  alias ServiceRadar.Inventory.Identity.SourceRetirementWorker
  alias ServiceRadar.Inventory.IntegrationIdentity
  alias ServiceRadar.Inventory.Sync.ParameterChunking
  alias ServiceRadar.Repo

  require Logger

  @max_devices 100_000
  @max_metadata_bytes 16 * 1024
  @lookup_chunk_size 5_000
  @pipeline :device_source_observation_ingestor
  @db_prefix "platform"
  @observations_table "device_source_observations"
  @snapshots_table "device_source_snapshots"
  @hash_pattern ~r/^[0-9a-f]{64}$/i
  @instance_pattern ~r/^[A-Za-z0-9._-]{1,128}$/
  @source_pattern ~r/^[a-z0-9][a-z0-9_.-]{0,127}$/
  @metadata_key_pattern ~r/^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$/
  @replace_observation_fields [
    :device_id,
    :source_integration_id,
    :collection_id,
    :content_hash,
    :query_hash,
    :present,
    :last_observed_at,
    :absent_since,
    :hostname,
    :ip,
    :mac,
    :serial_number,
    :vendor_name,
    :model,
    :device_type,
    :site_name,
    :management_status,
    :metadata,
    :updated_at
  ]
  @replace_snapshot_fields [
    :collection_id,
    :content_hash,
    :query_hash,
    :observed_at,
    :activated_at,
    :device_count,
    :absent_count,
    :metadata,
    :updated_at
  ]

  @spec ingest(map(), [map()], map(), keyword()) :: :ok | {:error, term()}
  def ingest(envelope, updates, context, opts \\ [])

  def ingest(envelope, updates, context, opts) when is_map(envelope) and is_list(updates) do
    if complete_snapshot?(envelope) do
      resolver = Keyword.get(opts, :resolver, &resolve_device_ids/2)
      activator = Keyword.get(opts, :activator, &activate_snapshot/2)

      with {:ok, snapshot, source_devices} <-
             normalize_snapshot(envelope, updates, context, false),
           {:ok, device_ids} <- resolver.(source_devices, snapshot.partition),
           {:ok, observations} <- attach_device_ids(source_devices, device_ids) do
        normalize_activation_result(activator.(snapshot, observations))
      end
    else
      :ok
    end
  rescue
    error ->
      Logger.warning("Device source observation ingest failed: #{Exception.message(error)}")
      {:error, :source_observation_ingest_failed}
  end

  def ingest(_envelope, _updates, _context, _opts), do: :ok

  @doc """
  Activates a fully resolved source collection.

  This entry point is used when the source sync has already reconciled typed
  identifiers to canonical device UIDs. It shares the same transactional
  activation path and stale/idempotent protections as plugin snapshots.
  """
  @spec activate_resolved(map(), [map()], keyword()) :: :ok | {:error, term()}
  def activate_resolved(snapshot, observations, opts \\ [])

  def activate_resolved(snapshot, observations, opts)
      when is_map(snapshot) and is_list(observations) do
    activator = Keyword.get(opts, :activator, &activate_snapshot/2)

    with :ok <- validate_resolved_snapshot(snapshot, observations) do
      normalize_activation_result(activator.(snapshot, observations))
    end
  rescue
    error ->
      Logger.warning("Resolved source observation activation failed: #{Exception.message(error)}")
      {:error, :source_observation_ingest_failed}
  end

  def activate_resolved(_snapshot, _observations, _opts),
    do: {:error, :invalid_resolved_source_snapshot}

  @doc """
  Validates a source snapshot and rejects stale or conflicting collections
  before canonical device records are mutated.

  The activation transaction repeats this check while holding the per-source
  advisory lock. This preflight handles the normal stale/retry path; the
  activation check remains authoritative for concurrent collectors.

  With `allow_missing_integration_id: true`, a record with no integration id
  passes validation; every other check, including rejection of a malformed or
  foreign integration id, still applies. Such a snapshot must not be activated.
  """
  @spec preflight(map(), [map()], map(), keyword()) ::
          {:ok, :process | :idempotent} | {:error, term()}
  def preflight(envelope, updates, context, opts \\ [])

  def preflight(envelope, updates, context, opts) when is_map(envelope) and is_list(updates) do
    if complete_snapshot?(envelope) do
      checker = Keyword.get(opts, :checker, &check_snapshot/1)

      allow_missing? = Keyword.get(opts, :allow_missing_integration_id, false)

      with {:ok, snapshot, _source_devices} <-
             normalize_snapshot(envelope, updates, context, allow_missing?) do
        normalize_preflight_result(checker.(snapshot))
      end
    else
      {:ok, :process}
    end
  rescue
    error ->
      Logger.warning("Device source observation preflight failed: #{Exception.message(error)}")
      {:error, :source_observation_preflight_failed}
  end

  def preflight(_envelope, _updates, _context, _opts), do: {:ok, :process}

  defp normalize_snapshot(envelope, updates, context, allow_missing?) do
    metadata = map_value(envelope, "metadata")
    partition = snapshot_partition(updates, context)
    source = string_value(envelope, "source")
    source_instance = string_value(metadata, "source_instance")
    collection_id = string_value(envelope, "collection_id")
    content_hash = string_value(envelope, "reference_hash")
    query_hash = string_value(metadata, "query_hash")
    observed_at = parse_observed_at(string_value(envelope, "observed_at"))

    cond do
      metadata["snapshot_complete"] != true ->
        {:error, :incomplete_source_snapshot}

      not valid_source?(source) ->
        {:error, :invalid_inventory_source}

      not valid_instance?(source_instance) ->
        {:error, :invalid_source_instance}

      not bounded_string?(collection_id, 160) ->
        {:error, :invalid_collection_id}

      not valid_hash?(content_hash) ->
        {:error, :invalid_content_hash}

      query_hash not in [nil, ""] and not valid_hash?(query_hash) ->
        {:error, :invalid_query_hash}

      is_nil(observed_at) ->
        {:error, :invalid_snapshot_timestamp}

      length(updates) > @max_devices ->
        {:error, :source_snapshot_device_limit_exceeded}

      true ->
        snapshot = %{
          partition: partition,
          source: source,
          source_instance: source_instance,
          collection_id: collection_id,
          content_hash: String.downcase(content_hash),
          query_hash: downcase_or_nil(query_hash),
          observed_at: observed_at,
          metadata:
            Map.take(metadata, [
              "page_count",
              "received_rows",
              "unique_devices",
              "invalid_rows",
              "duplicate_rows"
            ])
        }

        with {:ok, devices} <- normalize_source_devices(updates, snapshot, allow_missing?),
             true <- unique_source_objects?(devices) do
          {:ok, snapshot, devices}
        else
          false -> {:error, :duplicate_source_object}
          {:error, _} = error -> error
        end
    end
  end

  defp normalize_source_devices(updates, snapshot, allow_missing?) do
    updates
    |> Enum.reduce_while({:ok, []}, fn update, {:ok, acc} ->
      case normalize_source_device(update, snapshot, allow_missing?) do
        {:ok, device} -> {:cont, {:ok, [device | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, devices} -> {:ok, Enum.reverse(devices)}
      error -> error
    end
  end

  defp validate_resolved_snapshot(snapshot, observations) do
    ids = Enum.map(observations, &Map.get(&1, :source_object_id))

    cond do
      not valid_source?(Map.get(snapshot, :source)) ->
        {:error, :invalid_inventory_source}

      not valid_instance?(Map.get(snapshot, :source_instance)) ->
        {:error, :invalid_source_instance}

      not bounded_string?(Map.get(snapshot, :collection_id), 160) ->
        {:error, :invalid_collection_id}

      not valid_hash?(Map.get(snapshot, :content_hash)) ->
        {:error, :invalid_content_hash}

      not is_struct(Map.get(snapshot, :observed_at), DateTime) ->
        {:error, :invalid_snapshot_timestamp}

      length(observations) > @max_devices ->
        {:error, :source_snapshot_device_limit_exceeded}

      length(ids) != length(Enum.uniq(ids)) ->
        {:error, :duplicate_source_object}

      Enum.any?(observations, &(not valid_resolved_observation?(&1, snapshot))) ->
        {:error, :invalid_resolved_source_observation}

      true ->
        :ok
    end
  end

  defp valid_resolved_observation?(observation, snapshot) do
    is_map(observation) and bounded_string?(Map.get(observation, :device_id), 160) and
      bounded_string?(Map.get(observation, :source_object_id), 160) and
      bounded_string?(Map.get(observation, :source_integration_id), 320) and
      Map.get(observation, :partition) == Map.get(snapshot, :partition) and
      Map.get(observation, :source) == Map.get(snapshot, :source) and
      Map.get(observation, :source_instance) == Map.get(snapshot, :source_instance) and
      Map.get(observation, :collection_id) == Map.get(snapshot, :collection_id)
  end

  defp normalize_source_device(update, snapshot, allow_missing?) do
    metadata = map_value(update, "metadata")
    source_object_id = string_value(update, "device_id")
    source_integration_id = string_value(metadata, "integration_id")
    source_metadata = bounded_source_metadata(metadata)

    cond do
      not bounded_string?(source_object_id, 160) ->
        {:error, :invalid_source_object_id}

      not (allow_missing? and blank_integration_id?(Map.get(metadata, "integration_id"))) and
          (not bounded_string?(source_integration_id, 320) or
             not String.starts_with?(source_integration_id, snapshot.source <> ":")) ->
        {:error, :invalid_source_integration_id}

      source_metadata == :too_large ->
        {:error, :source_metadata_too_large}

      true ->
        {:ok,
         %{
           partition: snapshot.partition,
           source: snapshot.source,
           source_instance: snapshot.source_instance,
           source_object_id: source_object_id,
           source_integration_id: source_integration_id,
           collection_id: snapshot.collection_id,
           content_hash: snapshot.content_hash,
           query_hash: snapshot.query_hash,
           present: true,
           first_observed_at: snapshot.observed_at,
           last_observed_at: snapshot.observed_at,
           absent_since: nil,
           hostname: bounded_value(update, "hostname", 512),
           ip: bounded_value(update, "ip", 128),
           mac: bounded_value(update, "mac", 256),
           serial_number: bounded_value(metadata, "serial_number", 256),
           vendor_name: bounded_value(metadata, "vendor_name", 256),
           model: bounded_value(metadata, "model", 256),
           device_type: bounded_value(metadata, "device_type", 128),
           site_name: bounded_value(metadata, "site_name", 256),
           management_status: bounded_value(metadata, "status", 128),
           metadata: source_metadata
         }}
    end
  end

  defp blank_integration_id?(nil), do: true
  defp blank_integration_id?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank_integration_id?(_value), do: false

  defp bounded_source_metadata(metadata) do
    bounded = map_value(metadata, "source_metadata")

    case {safe_metadata_value?(bounded, 0), Jason.encode(bounded)} do
      {true, {:ok, encoded}} when byte_size(encoded) <= @max_metadata_bytes -> bounded
      _ -> :too_large
    end
  end

  defp safe_metadata_value?(value, _depth)
       when is_nil(value) or is_boolean(value) or is_number(value), do: true

  defp safe_metadata_value?(value, _depth) when is_binary(value), do: byte_size(value) <= 4_096

  defp safe_metadata_value?(value, depth) when is_list(value) and depth < 5 do
    length(value) <= 128 and Enum.all?(value, &safe_metadata_value?(&1, depth + 1))
  end

  defp safe_metadata_value?(value, depth) when is_map(value) and depth < 5 do
    map_size(value) <= 128 and
      Enum.all?(value, fn {key, nested} ->
        is_binary(key) and Regex.match?(@metadata_key_pattern, key) and
          safe_metadata_value?(nested, depth + 1)
      end)
  end

  defp safe_metadata_value?(_value, _depth), do: false

  defp unique_source_objects?(devices) do
    ids = Enum.map(devices, & &1.source_object_id)
    length(ids) == length(Enum.uniq(ids))
  end

  defp resolve_device_ids([], _partition), do: {:ok, %{}}

  defp resolve_device_ids(source_devices, partition) do
    integration_ids = Enum.map(source_devices, & &1.source_integration_id)
    mappings = fetch_integration_id_mappings(integration_ids, partition)
    unresolved = Enum.count(integration_ids, &(not Map.has_key?(mappings, &1)))

    if unresolved == 0,
      do: {:ok, mappings},
      else: {:error, {:unresolved_source_identifiers, unresolved}}
  end

  defp fetch_integration_id_mappings(integration_ids, partition),
    do: fetch_identifier_mappings(:integration_id, integration_ids, partition)

  defp fetch_identifier_mappings(_identifier_type, [], _partition), do: %{}

  defp fetch_identifier_mappings(identifier_type, values, partition) do
    values
    |> Enum.chunk_every(@lookup_chunk_size)
    |> Enum.flat_map(fn chunk ->
      Repo.all(
        from(identifier in DeviceIdentifier,
          where:
            identifier.identifier_type == ^identifier_type and
              identifier.identifier_value in ^chunk and identifier.partition == ^partition,
          select: {identifier.identifier_value, identifier.device_id}
        )
      )
    end)
    |> Map.new()
  end

  defp attach_device_ids(source_devices, device_ids) do
    observations =
      Enum.map(source_devices, fn device ->
        Map.put(device, :device_id, Map.get(device_ids, device.source_integration_id))
      end)

    if Enum.any?(observations, &is_nil(&1.device_id)) do
      {:error, :unresolved_source_identifier}
    else
      {:ok, observations}
    end
  end

  defp activate_snapshot(snapshot, observations),
    do: activate_snapshot(snapshot, observations, 1, %{})

  # Pin every observation device before opening the activation transaction, then
  # acquire the instance advisory lock before Fence.fenced_write locks device rows
  # FOR NO KEY UPDATE in uid order (matching SourceRetirement.retire_device). Every
  # absent, merged, stale, and ownership-mismatched pin is collected together on
  # both attempts before consuming the single retry so absent-marking and
  # retirement stay atomic. Expected read-only outcomes (withheld, refusal) return
  # as tagged values so Ash.transact does not wrap them in an Ash error struct
  # (matching MergeEngine.transaction_refusal/1). On retry, unchanged siblings keep
  # their original pins; a second transition abandons the snapshot with telemetry.
  defp activate_snapshot(snapshot, observations, attempt, preserved_pins) do
    new_pins =
      observations
      |> Enum.map(& &1.device_id)
      |> Enum.reject(&Map.has_key?(preserved_pins, &1))
      |> Fence.pin_batch()

    pins = Map.merge(new_pins, preserved_pins)

    run_test_hook(:device_source_observation_after_pin)

    {pins, retained} = Fence.take_retained(pins, @pipeline)
    observations = Enum.reject(observations, &MapSet.member?(retained, &1.device_id))

    absent =
      pins
      |> Enum.filter(fn {_uid, pin} -> pin == :absent end)
      |> MapSet.new(&elem(&1, 0))

    Enum.each(absent, &Fence.report_stale(@pipeline, &1, :absent, :absent))

    write_fenced_snapshot(snapshot, observations, pins, absent, attempt)
  end

  defp write_fenced_snapshot(snapshot, observations, pins, absent, attempt) do
    case NotificationQueue.transact([Device], fn ->
           lock_snapshot_instance(snapshot)

           fenced_result =
             Fence.fenced_write(pins, @pipeline, fn stale ->
               mismatched =
                 observations
                 |> mismatched_ownership_ids(snapshot)
                 |> MapSet.difference(stale)
                 |> MapSet.difference(absent)

               Enum.each(mismatched, &Fence.report_stale_target(@pipeline, &1, Map.get(pins, &1)))
               all_stale = stale |> MapSet.union(absent) |> MapSet.union(mismatched)

               if MapSet.size(all_stale) > 0 do
                 {:ok, {:withheld, all_stale}}
               else
                 do_activate_snapshot(snapshot, observations)
               end
             end)

           case fenced_result do
             {:ok, {{:withheld, all_stale}, _fenced_stale}} ->
               {:withheld, all_stale}

             {:ok, {{:refusal, reason}, _fenced_stale}} ->
               {:refusal, reason}

             {:ok, {{:committed, stats}, _fenced_stale}} ->
               {:committed, stats}

             {:error, _} = error ->
               error
           end
         end) do
      {:ok, {:withheld, all_stale}} ->
        handle_stale_pins(snapshot, observations, pins, all_stale, attempt)

      {:ok, {:refusal, reason}} ->
        {:error, reason}

      {:ok, {:committed, stats}} ->
        maybe_enqueue_retirement(snapshot, stats)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp lock_snapshot_instance(snapshot) do
    lock_key = Enum.join([snapshot.partition, snapshot.source, snapshot.source_instance], ":")
    _ = Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [lock_key])
    :ok
  end

  defp handle_stale_pins(snapshot, observations, pins, stale, 1) do
    unchanged_uids =
      observations
      |> Enum.reject(&MapSet.member?(stale, &1.device_id))
      |> Enum.map(& &1.device_id)
      |> Enum.uniq()

    preserved_pins = Map.take(pins, unchanged_uids)
    updated = re_resolve_observations(observations, stale, snapshot)

    activate_snapshot(snapshot, updated, 2, preserved_pins)
  end

  defp handle_stale_pins(_snapshot, _observations, pins, stale, _attempt) do
    pins
    |> Map.take(MapSet.to_list(stale))
    |> Fence.abandon(@pipeline)

    {:error, :identity_fence_stale}
  end

  defp re_resolve_observations(observations, stale, snapshot) do
    stale_obs = Enum.filter(observations, &MapSet.member?(stale, &1.device_id))
    owner_map = resolve_ownership_map(stale_obs, snapshot)
    actor = SystemActor.system(@pipeline)

    resolved_by_object =
      Map.new(stale_obs, fn observation ->
        uid = Map.get(owner_map, observation.source_object_id) || observation.device_id
        {observation.source_object_id, uid}
      end)

    canonical_cache =
      resolved_by_object
      |> Map.values()
      |> Enum.uniq()
      |> Map.new(fn uid -> {uid, Resolver.follow_canonical_device_id(uid, actor)} end)

    Enum.map(observations, fn observation ->
      if MapSet.member?(stale, observation.device_id) do
        re_resolved = Map.fetch!(resolved_by_object, observation.source_object_id)
        %{observation | device_id: Map.fetch!(canonical_cache, re_resolved)}
      else
        observation
      end
    end)
  end

  defp mismatched_ownership_ids([], _snapshot), do: MapSet.new()

  defp mismatched_ownership_ids(observations, snapshot) do
    owner_map = resolve_ownership_map(observations, snapshot)

    observations
    |> Enum.filter(fn observation ->
      owner = Map.get(owner_map, observation.source_object_id)
      is_binary(owner) and owner != observation.device_id
    end)
    |> MapSet.new(& &1.device_id)
  end

  defp resolve_ownership_map(observations, snapshot) do
    scoped_map = fetch_scoped_identifier_mappings(observations, snapshot)

    integration_map =
      observations
      |> Enum.map(& &1.source_integration_id)
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()
      |> fetch_integration_id_mappings(snapshot.partition)

    Map.new(observations, fn observation ->
      owner =
        Map.get(scoped_map, observation.source_object_id) ||
          Map.get(integration_map, observation.source_integration_id)

      {observation.source_object_id, owner}
    end)
  end

  # Exact source collections (currently Armis) register typed identifiers in a
  # source-scoped partition (`<partition>:armis:<instance>`) and derive their
  # integration_id via `IntegrationIdentity.scoped_device_id/3`, while
  # `ArmisSourceSnapshot` passes `armis:source:<instance>:<object>` as
  # `source_integration_id`. Look up the authoritative typed identifier first,
  # then the derived scoped integration_id, before falling back to the raw
  # `source_integration_id` lookup.
  defp fetch_scoped_identifier_mappings([], _snapshot), do: %{}

  defp fetch_scoped_identifier_mappings(stale_obs, snapshot) do
    case SourceAuthorityGuard.collection_scope(snapshot.source, snapshot.source_instance) do
      {:ok, %{identifier_type: identifier_type, partition_suffix: partition_suffix}} ->
        scoped_partition = snapshot.partition <> partition_suffix
        object_ids = stale_obs |> Enum.map(& &1.source_object_id) |> Enum.uniq()

        typed_map = fetch_identifier_mappings(identifier_type, object_ids, scoped_partition)
        missing_obs = Enum.reject(stale_obs, &Map.has_key?(typed_map, &1.source_object_id))

        missing_obs
        |> fetch_derived_integration_mappings(snapshot, scoped_partition)
        |> Map.merge(typed_map)

      :error ->
        %{}
    end
  end

  defp fetch_derived_integration_mappings([], _snapshot, _scoped_partition), do: %{}

  defp fetch_derived_integration_mappings(observations, snapshot, scoped_partition) do
    id_to_object =
      observations
      |> Enum.flat_map(fn observation ->
        case IntegrationIdentity.scoped_device_id(
               snapshot.source,
               snapshot.source_instance,
               observation.source_object_id
             ) do
          value when is_binary(value) and value != "" -> [{value, observation.source_object_id}]
          _ -> []
        end
      end)
      |> Map.new()

    id_to_object
    |> Map.keys()
    |> fetch_integration_id_mappings(scoped_partition)
    |> Map.new(fn {integration_id, device_id} ->
      {Map.fetch!(id_to_object, integration_id), device_id}
    end)
  end

  # Test-only barrier between pinning and the fenced write
  # (Application env :identity_fence_test_hooks). Production leaves it unset.
  defp run_test_hook(event) do
    case Application.get_env(:serviceradar_core, :identity_fence_test_hooks) do
      %{^event => fun} when is_function(fun, 0) -> fun.()
      _ -> :ok
    end
  end

  # Retirement runs once the collection that proved the absences has committed, never during
  # ingest (`SourceRetirement`).
  defp maybe_enqueue_retirement(snapshot, %{source_retirement: {:ok, _counts}}),
    do: SourceRetirementWorker.enqueue(snapshot)

  defp maybe_enqueue_retirement(_snapshot, _stats), do: :ok

  defp check_snapshot(snapshot) do
    current =
      from(source_snapshot in @snapshots_table,
        where:
          source_snapshot.partition == ^snapshot.partition and
            source_snapshot.source == ^snapshot.source and
            source_snapshot.source_instance == ^snapshot.source_instance,
        select: %{
          id: source_snapshot.id,
          collection_id: source_snapshot.collection_id,
          content_hash: source_snapshot.content_hash,
          query_hash: source_snapshot.query_hash,
          observed_at: source_snapshot.observed_at,
          absent_count: source_snapshot.absent_count,
          inserted_at: source_snapshot.inserted_at
        }
      )
      |> Repo.one(prefix: @db_prefix)
      |> normalize_snapshot_row()

    case snapshot_disposition(current, snapshot) do
      :activate -> {:ok, :process}
      :idempotent -> idempotent_disposition(snapshot)
      {:reject, reason} -> {:error, reason}
    end
  end

  # An unchanged collection skips the device writes only while no device it names can be
  # revived. A member soft-deleted with a revivable reason since activation (such as a
  # non-retained cleanup, not a merge, source retirement, or operator deletion) is otherwise
  # never written back: the source keeps sending the same collection, so the skip would hold
  # forever. Processing it re-runs the device sync, which revives the member; activation
  # itself stays idempotent.
  defp idempotent_disposition(snapshot) do
    if nothing_to_revive?(snapshot), do: {:ok, :idempotent}, else: {:ok, :process}
  end

  # A member whose tombstone the device upsert never writes back (merged away, or a
  # retained reason) counts as settled: re-running the sync for it would repeat on every
  # replay and revive nothing.
  defp nothing_to_revive?(snapshot) do
    unrevivable = ["merged" | Device.retained_reasons()]

    not Repo.exists?(
      from(observation in @observations_table,
        left_join: device in "ocsf_devices",
        on:
          device.uid == observation.device_id and
            (is_nil(device.deleted_at) or device.deleted_reason in ^unrevivable),
        where:
          observation.partition == ^snapshot.partition and
            observation.source == ^snapshot.source and
            observation.source_instance == ^snapshot.source_instance and
            observation.collection_id == ^snapshot.collection_id and
            observation.present == true and
            is_nil(device.uid)
      ),
      prefix: @db_prefix
    )
  end

  defp do_activate_snapshot(snapshot, observations) do
    now = DateTime.truncate(DateTime.utc_now(), :microsecond)

    current =
      from(source_snapshot in @snapshots_table,
        where:
          source_snapshot.partition == ^snapshot.partition and
            source_snapshot.source == ^snapshot.source and
            source_snapshot.source_instance == ^snapshot.source_instance,
        select: %{
          id: source_snapshot.id,
          collection_id: source_snapshot.collection_id,
          content_hash: source_snapshot.content_hash,
          query_hash: source_snapshot.query_hash,
          observed_at: source_snapshot.observed_at,
          absent_count: source_snapshot.absent_count,
          inserted_at: source_snapshot.inserted_at
        },
        lock: "FOR UPDATE"
      )
      |> Repo.one(prefix: @db_prefix)
      |> normalize_snapshot_row()

    case snapshot_disposition(current, snapshot) do
      :idempotent ->
        {:ok, {:committed, %{status: :idempotent, absent_count: current.absent_count}}}

      :activate ->
        records =
          Enum.map(observations, fn observation ->
            observation
            |> Map.put(:id, Ecto.UUID.bingenerate())
            |> Map.put(:inserted_at, now)
            |> Map.put(:updated_at, now)
          end)

        if records != [] do
          # Postgres's wire protocol caps a single query at 65535 bound parameters
          # (Postgrex raises "postgresql protocol can not handle N parameters" past
          # that). insert_all/3 does not chunk on its own, so a collection large
          # enough to cross that line at this table's field count -- reached for
          # the first time only once a full 50k-device sync actually got this far
          # -- fails the whole activation. Chunk by the batch's bound columns
          # instead of a fixed record count so this stays correct if fields are
          # added; the chunker sizes on the union of every row's keys, so rows
          # carrying optional columns a sibling lacks still stay under the cap.
          records
          |> ParameterChunking.insert_all_chunks()
          |> Enum.each(fn batch ->
            Repo.insert_all(@observations_table, batch,
              prefix: @db_prefix,
              on_conflict: {:replace, @replace_observation_fields},
              conflict_target: [:partition, :source, :source_instance, :source_object_id]
            )
          end)
        end

        {absent_count, _} =
          Repo.update_all(
            from(observation in @observations_table,
              where:
                observation.partition == ^snapshot.partition and
                  observation.source == ^snapshot.source and
                  observation.source_instance == ^snapshot.source_instance and
                  observation.present == true and
                  observation.collection_id != ^snapshot.collection_id
            ),
            [set: [present: false, absent_since: snapshot.observed_at, updated_at: now]],
            prefix: @db_prefix
          )

        snapshot_record = %{
          id: current_id(current),
          partition: snapshot.partition,
          source: snapshot.source,
          source_instance: snapshot.source_instance,
          collection_id: snapshot.collection_id,
          content_hash: snapshot.content_hash,
          query_hash: snapshot.query_hash,
          observed_at: snapshot.observed_at,
          activated_at: now,
          device_count: length(observations),
          absent_count: absent_count,
          metadata: snapshot.metadata,
          inserted_at: current_inserted_at(current, now),
          updated_at: now
        }

        Repo.insert_all(@snapshots_table, [snapshot_record],
          prefix: @db_prefix,
          on_conflict: {:replace, @replace_snapshot_fields},
          conflict_target: [:partition, :source, :source_instance]
        )

        {:ok,
         {:committed,
          %{
            status: :activated,
            absent_count: absent_count,
            # Counted under the activation's lock and in its transaction: an exact collection's
            # absences count only if it activates.
            source_retirement: SourceRetirement.record_collection(snapshot)
          }}}

      {:reject, reason} ->
        {:ok, {:refusal, reason}}
    end
  end

  defp snapshot_disposition(nil, _snapshot), do: :activate

  defp snapshot_disposition(current, snapshot) do
    cond do
      current.collection_id == snapshot.collection_id and
        current.content_hash == snapshot.content_hash and
          current.query_hash == snapshot.query_hash ->
        :idempotent

      current.collection_id == snapshot.collection_id ->
        {:reject, :collection_content_mismatch}

      DateTime.before?(snapshot.observed_at, current.observed_at) ->
        {:reject, :stale_source_snapshot}

      true ->
        :activate
    end
  end

  defp current_id(nil), do: Ecto.UUID.bingenerate()
  defp current_id(current), do: current.id
  defp current_inserted_at(nil, now), do: now
  defp current_inserted_at(current, _now), do: current.inserted_at

  defp normalize_snapshot_row(nil), do: nil

  defp normalize_snapshot_row(row) do
    row
    |> Map.update!(:observed_at, &as_utc_datetime/1)
    |> Map.update!(:inserted_at, &as_utc_datetime/1)
  end

  defp as_utc_datetime(nil), do: nil
  defp as_utc_datetime(%DateTime{} = value), do: value

  defp as_utc_datetime(%NaiveDateTime{} = value), do: DateTime.from_naive!(value, "Etc/UTC")

  defp normalize_activation_result(:ok), do: :ok
  defp normalize_activation_result({:ok, _result}), do: :ok
  defp normalize_activation_result({:error, _reason} = error), do: error
  defp normalize_activation_result(_result), do: {:error, :invalid_snapshot_activation_result}

  defp normalize_preflight_result({:ok, result}) when result in [:process, :idempotent],
    do: {:ok, result}

  defp normalize_preflight_result({:error, _reason} = error), do: error
  defp normalize_preflight_result(_result), do: {:error, :invalid_snapshot_preflight_result}

  defp snapshot_partition([update | _], _context) do
    bounded_value(update, "partition", 128) || "default"
  end

  defp snapshot_partition([], context) do
    bounded_value(context, :partition, 128) || "default"
  end

  defp complete_snapshot?(envelope),
    do: map_value(envelope, "metadata")["snapshot_complete"] == true

  defp parse_observed_at(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, observed_at, _offset} -> DateTime.truncate(observed_at, :microsecond)
      _ -> nil
    end
  end

  defp parse_observed_at(_value), do: nil

  defp map_value(map, key) when is_map(map) do
    value = Map.get(map, key) || alternate_key_value(map, key)
    if is_map(value), do: value, else: %{}
  end

  defp map_value(_map, _key), do: %{}

  defp string_value(map, key) when is_map(map) do
    case Map.get(map, key) || alternate_key_value(map, key) do
      value when is_binary(value) -> value |> String.trim() |> blank_to_nil()
      value when is_integer(value) -> Integer.to_string(value)
      _ -> nil
    end
  end

  defp string_value(_map, _key), do: nil

  defp alternate_key_value(map, key) when is_binary(key) do
    Map.get(map, String.to_existing_atom(key))
  rescue
    ArgumentError -> nil
  end

  defp alternate_key_value(map, key) when is_atom(key), do: Map.get(map, Atom.to_string(key))

  defp bounded_value(map, key, max) do
    case string_value(map, key) do
      value when is_binary(value) and byte_size(value) <= max -> value
      _ -> nil
    end
  end

  defp bounded_string?(value, max),
    do: is_binary(value) and value != "" and byte_size(value) <= max

  defp valid_instance?(value), do: is_binary(value) and Regex.match?(@instance_pattern, value)
  defp valid_source?(value), do: is_binary(value) and Regex.match?(@source_pattern, value)
  defp valid_hash?(value), do: is_binary(value) and Regex.match?(@hash_pattern, value)
  defp downcase_or_nil(nil), do: nil
  defp downcase_or_nil(value), do: String.downcase(value)
  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value
end
