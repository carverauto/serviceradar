defmodule ServiceRadar.SweepJobs.SweepResultsIngestor do
  @moduledoc """
  Ingests sweep results and updates device inventory.

  Processes sweep results from agents and:
  - Stores SweepHostResult records for each scanned host
  - Updates SweepGroupExecution statistics
  - Updates device availability status in inventory
  - Adds "sweep" to discovery_sources array

  ## Message Format

  Expects sweep results in OCSF network activity format:

      %{
        "execution_id" => "uuid",
        "host_ip" => "192.168.1.100",
        "hostname" => "server1",
        "icmp_available" => true,
        "icmp_response_time_ns" => 1500000,
        "tcp_ports_open" => [22, 80],
        "last_sweep_time" => "2024-01-01T00:00:00Z"
      }

  ## Ash notifications

  The edge sweep projectors call `ingest_results/3` inside the EventWriter
  ledger transaction. Every Ash action here that produces notifications runs
  with `return_notifications?: true` and hands them to
  `ServiceRadar.Ash.NotificationQueue`, which sends them once that transaction
  commits, and right away when no transaction is open.

  ## Schema Isolation

  This module operates in schema-agnostic mode where the database connection's
  search_path (set by CNPG credentials) determines the schema.

  ## Usage

      SweepResultsIngestor.ingest_results(results, execution_id,
        actor: actor
      )
  """

  import Ecto.Query

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Ash.NotificationQueue
  alias ServiceRadar.Ash.Page
  alias ServiceRadar.Identity.DeviceAliasState
  alias ServiceRadar.Identity.DeviceLookup
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Inventory.Availability
  alias ServiceRadar.Inventory.Availability.LegacyWrites
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceAgentAvailability
  alias ServiceRadar.Inventory.DevicePubSub
  alias ServiceRadar.Inventory.Identity.Address
  alias ServiceRadar.Inventory.Identity.Fence
  alias ServiceRadar.Inventory.Identity.Ids
  alias ServiceRadar.Inventory.Identity.Resolver
  alias ServiceRadar.Inventory.IdentityReconciler
  alias ServiceRadar.Inventory.MergeAudit
  alias ServiceRadar.Repo
  alias ServiceRadar.SweepJobs.AliasRecency
  alias ServiceRadar.SweepJobs.DeletedDeviceAnswers
  alias ServiceRadar.SweepJobs.DiscoveryScope
  alias ServiceRadar.SweepJobs.MapperPromotion
  alias ServiceRadar.SweepJobs.PortCoverage
  alias ServiceRadar.SweepJobs.SweepGroup
  alias ServiceRadar.SweepJobs.SweepGroupExecution
  alias ServiceRadar.SweepJobs.SweepHostResult
  alias ServiceRadar.SweepJobs.SweepMonitorWorker
  alias ServiceRadar.SweepJobs.SweepPubSub

  require Ash.Expr
  require Ash.Query
  require Logger

  # Process in chunks to balance memory vs DB efficiency
  @batch_size 500
  @active_ip_unique_constraint "ocsf_devices_unique_active_ip_idx"
  @banner_grab_audit_failed_event [:serviceradar, :sweep, :banner_grab, :audit_failed]
  @merged_restore_skipped_event [:serviceradar, :sweep, :restore, :merged_skipped]
  @retained_restore_skipped_event [:serviceradar, :sweep, :restore, :retained_skipped]
  @seed_uid_collision_event [:serviceradar, :sweep, :seed, :uid_collision]
  @seed_uid_collision_table :serviceradar_sweep_seed_uid_collisions
  # How many uids of a seed's chain are tried before the host is left unseeded.
  @max_seed_uid_attempts 8
  @status_update_attempts 3
  @banner_grab_counter_dropped_event [
    :serviceradar,
    :sweep,
    :banner_grab,
    :counter_dropped
  ]
  # Allowlist of counter keys persisted into the audit `counters` map alongside
  # the expected value type. Values that do not satisfy the type are dropped
  # from the persisted summary (and emit a `:counter_dropped` telemetry event)
  # to prevent untrusted agent payloads from injecting hostile values
  # (negative ints, floats, binaries, maps, lists, etc.) into the audit row.
  @banner_grab_counter_keys %{
    "sweep_banner_grab_candidates_total" => :non_neg_integer,
    "sweep_banner_grab_probes_total" => :non_neg_integer,
    "sweep_banner_grab_match_batches_total" => :non_neg_integer,
    "sweep_banner_grab_match_batch_bytes_total" => :non_neg_integer,
    "sweep_banner_grab_bytes_received_total" => :non_neg_integer,
    "sweep_banner_grab_skipped_fresh_total" => :non_neg_integer,
    "sweep_banner_grab_skipped_backoff_total" => :non_neg_integer,
    "sweep_banner_grab_matches_total" => :non_neg_integer,
    "sweep_banner_grab_empty_response_total" => :non_neg_integer,
    "sweep_banner_grab_connection_reset_total" => :non_neg_integer,
    "sweep_banner_grab_timeout_total" => :non_neg_integer,
    "sweep_banner_grab_errors_total" => :non_neg_integer
  }
  @decline_reasons [
    :missing_sweep_group_id,
    :unresolved_sweep_group,
    :unresolved_execution_identity,
    :conflicting_execution_reporter,
    :conflicting_execution_group
  ]

  @doc """
  Whether an `ingest_results/3` error reason is a deliberate decline (skip or quarantine)
  rather than an execution/group lookup or persistence failure.
  """
  @spec declined_reason?(term()) :: boolean()
  def declined_reason?(reason), do: reason in @decline_reasons

  @doc """
  Ingest a batch of sweep results for an execution.

  ## Options
  - `:actor` - The actor performing the operation (defaults to system actor)
  - `:sweep_group_id` - The sweep group UUID (required to create execution if missing)
  - `:agent_id` - Reporter UID claimed by the legacy/body payload (forensic only)
  - `:authenticated_agent_id` - Reporter UID established by the trusted gateway
  - `:authenticated_partition_id` - Reporter partition established by the trusted gateway
  - `:config_version` - Config version hash for the execution
  - `:scanner_metrics` - Scanner performance metrics from the agent
  - `:banner_grab_summary` - Phase-level banner-grab counters from the agent
  - `:request_id` - Optional upstream request/correlation ID for audit rows
  - `:repo` - Repo for the execution/group lookups and execution insert (defaults to
    `ServiceRadar.Repo`); a caller inside a transaction passes its transaction repo

  Returns {:ok, stats} with processed counts or {:error, reason}.
  """
  @spec ingest_results([map()], String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def ingest_results(results, execution_id, opts \\ []) do
    # DB connection's search_path determines the schema
    actor = Keyword.get(opts, :actor, SystemActor.system(:sweep_results_ingestor))
    sweep_group_id = Keyword.get(opts, :sweep_group_id)
    reported_agent_id = Keyword.get(opts, :agent_id)
    authenticated_agent_id = Keyword.get(opts, :authenticated_agent_id)
    authenticated_partition_id = Keyword.get(opts, :authenticated_partition_id)
    config_version = Keyword.get(opts, :config_version)
    scanner_metrics = Keyword.get(opts, :scanner_metrics)
    banner_grab_summary = Keyword.get(opts, :banner_grab_summary)
    request_id = Keyword.get(opts, :request_id)
    expected_total_hosts = Keyword.get(opts, :expected_total_hosts)
    chunk_index = Keyword.get(opts, :chunk_index)
    total_chunks = Keyword.get(opts, :total_chunks)
    is_final = Keyword.get(opts, :is_final, true)
    is_cancelled = Keyword.get(opts, :is_cancelled, false)
    cancel_marker = Keyword.get(opts, :cancel_marker, false)
    marker_chunk_indexes = Keyword.get(opts, :marker_chunk_indexes)
    mapper_promotion_opts = Keyword.get(opts, :mapper_promotion_opts, [])
    repo = Keyword.get(opts, :repo, Repo)
    current_state? = Keyword.get(opts, :current_state, true)

    reporter_context =
      resolve_reporter_context(
        execution_id,
        sweep_group_id,
        reported_agent_id,
        authenticated_agent_id,
        authenticated_partition_id,
        repo
      )

    log_reporter_context(reporter_context, execution_id)

    results = List.wrap(results)
    total_count = length(results)

    Logger.info(
      "SweepResultsIngestor: Processing #{total_count} results for execution #{execution_id}"
    )

    # Ensure execution record exists (creates one if missing)
    case ensure_execution_or_skip(
           execution_id,
           reporter_context,
           config_version,
           expected_total_hosts,
           repo
         ) do
      {:skip, reason} ->
        {:error, reason}

      {:quarantine, reason} ->
        reporter_context = quarantine_reporter_context(reporter_context, reason)
        persist_quarantined_agent_availability(results, reporter_context, actor)
        {:error, reason}

      {:error, reason} ->
        {:error, reason}

      ready ->
        start_time = System.monotonic_time(:millisecond)

        results
        |> process_batches(
          execution_id,
          reporter_context,
          actor,
          {mapper_promotion_opts, current_state?}
        )
        |> finalize_results(
          execution_id,
          reporter_context.resolved_group_id,
          scanner_metrics,
          actor,
          total_count,
          start_time,
          expected_total_hosts: expected_total_hosts,
          banner_grab_summary: banner_grab_summary,
          request_id: request_id,
          chunk_index: chunk_index,
          total_chunks: total_chunks,
          is_final: is_final,
          is_cancelled: is_cancelled,
          cancel_marker: cancel_marker,
          marker_chunk_indexes: marker_chunk_indexes,
          reporter_context: reporter_context
        )
        |> supersede_after_ingest(ready, reporter_context, execution_id, actor, repo)
    end
  end

  # Superseding locks the group's older running executions, and recording the run locks the
  # sweep group row. Both run last, after the device rows, the inventory rollup lock and this
  # execution's own row, because a late batch of an older execution takes those in that order
  # and only then locks its execution row and, when it completes the run, the group row.
  # Taking either earlier, while creating this execution, closes a wait cycle with that batch.
  # An error inside a transaction leaves it aborted, so nothing more may run against it.
  defp supersede_after_ingest(result, :ok, _reporter_context, _execution_id, _actor, _repo),
    do: result

  defp supersede_after_ingest(
         result,
         {:created, started_at, insert},
         reporter_context,
         execution_id,
         actor,
         repo
       ) do
    if match?({:error, _}, result) and repo.in_transaction?() do
      result
    else
      maybe_mark_superseded_executions(reporter_context, execution_id, started_at)
      if insert == :inserted, do: record_group_execution(reporter_context, actor)
      result
    end
  end

  @doc """
  Process a single sweep result.

  Convenience function for processing individual results (e.g., from streaming).
  """
  @spec ingest_single(map(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def ingest_single(result, execution_id, opts \\ []) do
    ingest_results([result], execution_id, opts)
  end

  # Private functions

  defp resolve_reporter_context(
         execution_id,
         supplied_group_id,
         reported_agent_id,
         authenticated_agent_id,
         authenticated_partition_id,
         repo
       ) do
    execution_result = load_execution_identity(execution_id, repo)
    execution = execution_from_result(execution_result)
    supplied_group_uuid = valid_uuid_or_nil(supplied_group_id)

    {resolved_group_id, group_identity_consistent?} =
      resolve_group_identity(execution, supplied_group_id, supplied_group_uuid)

    group_result =
      case execution_result do
        {:ok, _execution} -> load_sweep_group(resolved_group_id, repo)
        {:error, _reason} -> {:ok, nil}
      end

    group = group_from_result(group_result)
    authenticated_agent_id = valid_reporter_uid(authenticated_agent_id)
    authenticated_partition_id = valid_partition_id(authenticated_partition_id)
    reported_agent_id = forensic_reporter_uid(reported_agent_id)
    reporter_agent_id = authenticated_agent_id || valid_reporter_uid(reported_agent_id)

    {expectation, expectation_reason} =
      reporter_expectation(
        execution_result,
        execution,
        group_result,
        group,
        group_identity_consistent?,
        authenticated_agent_id,
        authenticated_partition_id
      )

    %{
      authenticated_agent_id: authenticated_agent_id,
      authenticated_partition_id: authenticated_partition_id,
      execution: execution,
      execution_result: execution_result,
      expectation: expectation,
      expectation_reason: expectation_reason,
      group: group,
      group_result: group_result,
      reported_agent_id: reported_agent_id,
      reporter_agent_id: reporter_agent_id,
      resolved_group_id: resolved_group_id
    }
  end

  defp load_execution_identity(execution_id, repo) do
    case valid_uuid_or_nil(execution_id) do
      nil ->
        {:error, :invalid_execution_id}

      execution_id ->
        {:ok,
         repo.one(
           from(e in SweepGroupExecution,
             where: e.id == ^execution_id,
             select: %{
               id: e.id,
               sweep_group_id: e.sweep_group_id,
               agent_id: e.agent_id
             }
           )
         )}
    end
  rescue
    error -> {:error, {:execution_lookup_failed, error}}
  end

  defp execution_from_result({:ok, execution}), do: execution
  defp execution_from_result({:error, _reason}), do: nil

  defp resolve_group_identity(%{sweep_group_id: execution_group_id}, supplied, supplied_uuid) do
    consistent? =
      not identity_supplied?(supplied) or
        (not is_nil(supplied_uuid) and supplied_uuid == execution_group_id)

    {execution_group_id, consistent?}
  end

  defp resolve_group_identity(nil, _supplied, supplied_uuid), do: {supplied_uuid, true}

  defp load_sweep_group(nil, _repo), do: {:ok, nil}

  defp load_sweep_group(group_id, repo) do
    {:ok, repo.get(SweepGroup, group_id)}
  rescue
    error -> {:error, {:group_lookup_failed, error}}
  end

  defp group_from_result({:ok, group}), do: group
  defp group_from_result({:error, _reason}), do: nil

  defp reporter_expectation(
         execution_result,
         execution,
         group_result,
         group,
         group_identity_consistent?,
         authenticated_agent_id,
         authenticated_partition_id
       ) do
    cond do
      is_nil(authenticated_agent_id) ->
        {:unknown, :missing_authenticated_reporter}

      match?({:error, _reason}, execution_result) ->
        {:unknown, :unresolved_execution_identity}

      match?({:error, _reason}, group_result) or is_nil(group) ->
        {:unknown, :unresolved_group_identity}

      not group_identity_consistent? ->
        {:unknown, :conflicting_group_identity}

      not execution_reporter_consistent?(execution, authenticated_agent_id) ->
        {:unknown, :conflicting_execution_reporter}

      group.agent_ids == [] and is_nil(authenticated_partition_id) ->
        {:unknown, :missing_authenticated_partition}

      group.agent_ids == [] and authenticated_partition_id == group.partition ->
        {:expected, :partition_assignment}

      group.agent_ids == [] ->
        {:unexpected, :outside_partition_assignment}

      is_list(group.agent_ids) and authenticated_agent_id in group.agent_ids ->
        {:expected, :selected_assignment}

      is_list(group.agent_ids) ->
        {:unexpected, :outside_assignment}

      true ->
        {:unknown, :malformed_group_assignment}
    end
  end

  defp execution_reporter_consistent?(nil, _authenticated_agent_id), do: true

  defp execution_reporter_consistent?(%{agent_id: execution_agent_id}, authenticated_agent_id)
       when execution_agent_id in [nil, ""], do: not is_nil(authenticated_agent_id)

  defp execution_reporter_consistent?(%{agent_id: execution_agent_id}, authenticated_agent_id),
    do: valid_reporter_uid(execution_agent_id) == authenticated_agent_id

  defp identity_supplied?(value) when is_binary(value), do: String.trim(value) != ""
  defp identity_supplied?(nil), do: false
  defp identity_supplied?(_value), do: true

  defp valid_reporter_uid(value) when is_binary(value) do
    if value != "" and String.trim(value) == value, do: value
  end

  defp valid_reporter_uid(_value), do: nil

  defp valid_partition_id(value) when is_binary(value) do
    if value != "" and String.trim(value) == value, do: value
  end

  defp valid_partition_id(_value), do: nil

  defp forensic_reporter_uid(value) when is_binary(value) do
    if String.trim(value) != "", do: value
  end

  defp forensic_reporter_uid(_value), do: nil

  defp log_reporter_context(context, execution_id) do
    maybe_log_reporter_mismatch(context, execution_id)

    cond do
      match?({:error, _reason}, context.execution_result) ->
        :ok

      match?({:error, _reason}, context.group_result) ->
        :ok

      context.expectation == :expected ->
        :ok

      context.expectation == :unexpected ->
        Logger.warning(
          "SweepResultsIngestor: ANOMALOUS SWEEP ASSIGNMENT for group " <>
            "#{inspect(context.resolved_group_id)}: authenticated reporter " <>
            "#{inspect(context.authenticated_agent_id)} is outside the persisted assignment"
        )

      context.expectation == :unknown ->
        Logger.warning(
          "SweepResultsIngestor: SWEEP REPORTER EXPECTATION UNKNOWN for execution " <>
            "#{inspect(execution_id)}, group #{inspect(context.resolved_group_id)}, " <>
            "reporter #{inspect(context.reporter_agent_id)}: #{context.expectation_reason}"
        )
    end
  end

  defp maybe_log_reporter_mismatch(
         %{authenticated_agent_id: authenticated, reported_agent_id: reported},
         execution_id
       )
       when is_binary(authenticated) and is_binary(reported) and authenticated != reported do
    Logger.warning(
      "SweepResultsIngestor: SWEEP REPORTER IDENTITY MISMATCH for execution " <>
        "#{inspect(execution_id)}: authenticated reporter #{inspect(authenticated)}, " <>
        "payload reporter #{inspect(reported)}"
    )
  end

  defp maybe_log_reporter_mismatch(_context, _execution_id), do: :ok

  defp ensure_execution_or_skip(
         execution_id,
         reporter_context,
         config_version,
         expected_total_hosts,
         repo
       ) do
    case ensure_execution_exists(
           execution_id,
           reporter_context,
           config_version,
           expected_total_hosts,
           repo
         ) do
      :ok ->
        :ok

      {:created, _started_at, _insert} = created ->
        created

      {:error, :missing_sweep_group_id} ->
        Logger.warning(
          "SweepResultsIngestor: Skipping results for execution #{execution_id} because sweep_group_id is missing"
        )

        {:skip, :missing_sweep_group_id}

      {:error, :unresolved_sweep_group} ->
        Logger.warning(
          "SweepResultsIngestor: Skipping results for execution #{execution_id} because the persisted sweep group cannot be resolved"
        )

        {:skip, :unresolved_sweep_group}

      {:error, reason}
      when reason in [:conflicting_execution_reporter, :conflicting_execution_group] ->
        Logger.warning(
          "SweepResultsIngestor: Quarantining results for execution #{execution_id}: #{reason}"
        )

        {:quarantine, reason}

      {:error, :unresolved_execution_identity} ->
        {:skip, :unresolved_execution_identity}

      {:error, reason} ->
        Logger.error(
          "SweepResultsIngestor: Failed to ensure execution exists: #{inspect(reason)}"
        )

        {:error, reason}
    end
  end

  defp quarantine_reporter_context(reporter_context, reason) do
    %{reporter_context | expectation: :unknown, expectation_reason: reason}
  end

  defp persist_quarantined_agent_availability(results, reporter_context, actor) do
    ips = results |> Enum.map(&extract_ip/1) |> Enum.reject(&is_nil/1) |> Enum.uniq()
    partition = sweep_group_partition(reporter_context.group)

    device_map =
      DeviceLookup.batch_lookup_by_ip(ips,
        actor: actor,
        include_deleted: true,
        use_cache: false,
        partition: partition
      )

    {created_device_map, _seed_uid_collisions, _withheld} =
      create_available_unknown_devices(
        results,
        ips -- Map.keys(device_map),
        reporter_context.group,
        actor,
        partition,
        track_collisions?: false
      )

    all_devices =
      device_map
      |> Map.merge(created_device_map)
      |> Map.drop(stale_alias_failure_ips(results, device_map))

    pins = pin_live_devices(all_devices)

    {original_batches, retried_batches, _pins} =
      fresh_for_upsert([{results, all_devices}], pins, reporter_context, actor, false)

    _accepted =
      upsert_agent_availability(
        original_batches ++ retried_batches,
        nil,
        reporter_context,
        utc_now_usec()
      )

    :ok
  end

  defp process_batches(
         results,
         execution_id,
         reporter_context,
         actor,
         {mapper_promotion_opts, current_state?}
       ) do
    batches =
      results
      |> Enum.chunk_every(@batch_size)
      |> Enum.with_index(1)

    total_batches = max(1, ceil(length(results) / @batch_size))

    initial_stats = %{
      hosts_total: 0,
      hosts_available: 0,
      hosts_failed: 0,
      devices_updated: 0,
      devices_created: 0,
      seed_uid_collisions: 0,
      mapper_dispatched: 0,
      mapper_suppressed: 0,
      mapper_skipped: 0,
      mapper_failed: 0
    }

    {outcome, ingested_batches} =
      Enum.reduce_while(batches, {{:ok, initial_stats}, []}, fn {batch, batch_num},
                                                                {{:ok, acc_stats}, ingested} ->
        batch_start = System.monotonic_time(:millisecond)

        case process_batch(batch, execution_id, reporter_context, actor, current_state?) do
          {:ok, batch_stats, batch_devices} ->
            batch_elapsed = System.monotonic_time(:millisecond) - batch_start

            Logger.debug(
              "SweepResultsIngestor: Batch #{batch_num}/#{total_batches} (#{length(batch)} results) completed in #{batch_elapsed}ms"
            )

            merged_stats = merge_stats(acc_stats, batch_stats)

            {:cont, {{:ok, merged_stats}, [batch_devices | ingested]}}

          {:error, reason} ->
            Logger.error(
              "SweepResultsIngestor: Batch #{batch_num}/#{total_batches} failed: #{inspect(reason)}"
            )

            {:halt, {{:error, reason}, ingested}}
        end
      end)

    {batches_for_availability, pins, withheld} =
      ingested_batches
      |> Enum.reverse()
      |> Enum.reduce({[], %{}, []}, &collect_ingested_batch/2)

    batches_for_availability = Enum.reverse(batches_for_availability)

    # Availability for every batch whose host results were written (all of them, unless one
    # failed), in one pass for the whole ingest: see update_device_availability/6.
    # Results kept as history only leave current inventory state alone.
    if current_state? do
      update_device_availability(
        batches_for_availability,
        pins,
        execution_id,
        reporter_context,
        actor
      )

      batches_for_availability
      |> answered_devices()
      |> Kernel.++(withheld)
      |> Enum.map(fn {device_uid, result} -> {device_uid, result, result_observed_at(result)} end)
      |> DeletedDeviceAnswers.record(reporter_context.resolved_group_id)
    end

    case outcome do
      {:ok, stats} when current_state? ->
        promotion_stats =
          process_mapper_promotions(
            results,
            reporter_context,
            actor,
            mapper_promotion_opts
          )

        {:ok, merge_stats(stats, promotion_stats)}

      {:ok, _stats} = ok ->
        ok

      {:error, _} = error ->
        error
    end
  end

  defp collect_ingested_batch(
         {results, devices, batch_pins, batch_withheld},
         {acc, pins, withheld}
       ) do
    {[{results, devices} | acc],
     Map.merge(pins, batch_pins, fn _uid, first_pin, _later_pin -> first_pin end),
     withheld ++ batch_withheld}
  end

  defp answered_devices(batches) do
    Enum.flat_map(batches, fn {results, devices} ->
      for result <- results,
          result_available?(result),
          device_uid = device_id_for_ip(devices, extract_ip(result)),
          do: {device_uid, result}
    end)
  end

  defp finalize_results(
         {:ok, final_stats},
         execution_id,
         sweep_group_id,
         scanner_metrics,
         actor,
         total_count,
         start_time,
         opts
       ) do
    {execution, terminal} =
      update_execution(
        execution_id,
        sweep_group_id,
        final_stats,
        scanner_metrics,
        actor,
        opts
      )

    broadcast_execution_progress(
      execution_id,
      execution,
      terminal,
      final_stats,
      Keyword.get(opts, :chunk_index),
      Keyword.get(opts, :total_chunks)
    )

    elapsed = System.monotonic_time(:millisecond) - start_time
    rate = if elapsed > 0, do: Float.round(total_count / (elapsed / 1000), 1), else: 0

    Logger.info(
      "SweepResultsIngestor: Completed #{total_count} results in #{elapsed}ms (#{rate}/sec), " <>
        "available: #{final_stats.hosts_available}, failed: #{final_stats.hosts_failed}"
    )

    {:ok, final_stats}
  end

  defp finalize_results(
         {:error, _} = error,
         _execution_id,
         _sweep_group_id,
         _scanner_metrics,
         _actor,
         _total_count,
         _start_time,
         _opts
       ) do
    error
  end

  defp process_batch(results, execution_id, reporter_context, actor, current_state?) do
    # Step 1: Extract all IPs for bulk device lookup
    ips = results |> Enum.map(&extract_ip/1) |> Enum.reject(&is_nil/1) |> Enum.uniq()
    partition = sweep_group_partition(reporter_context.group)

    # Step 2: Resolve each address to the device it is attributed to, in this sweep group's
    # partition (isolation and monitoring copies of one address must not share status). A
    # live holder wins over a soft-deleted one; see DeviceLookup.batch_resolve_by_ip/2.
    resolved =
      DeviceLookup.batch_resolve_by_ip(ips,
        actor: actor,
        include_deleted: true,
        use_cache: false,
        partition: partition
      )

    device_map = Map.new(resolved, fn {ip, {record, _detected_alias}} -> {ip, record} end)
    known_ips = Map.keys(device_map)

    # Step 3: Unanswered probes of an alias the device has most likely left are not the
    # device's (AliasRecency). Read before any alias below is confirmed.
    stale_failure_ips = stale_alias_failure_ips(results, device_map)

    # Step 4: Confirm the detected aliases that resolved an answering address and create
    # devices for answering unknown hosts. Both are current inventory state, skipped for
    # late history-only records.
    {aliases_confirmed, {created_device_map, seed_uid_collisions, withheld}} =
      if current_state? do
        {maybe_confirm_detected_aliases(
           answered_detected_aliases(results, resolved),
           execution_id,
           reporter_context,
           actor
         ),
         create_available_unknown_devices(
           results,
           ips -- known_ips,
           reporter_context.group,
           actor,
           partition,
           track_collisions?: true,
           resolved_ips: known_ips
         )}
      else
        {0, {%{}, 0, []}}
      end

    # Step 5: Merge all device sources and pin live devices for the identity fence.
    # Pinning with `include_deleted: false` excludes tombstones so restoring an
    # eligible deleted device inside the availability pass (which bumps its
    # identity_revision) does not trip its own fence.
    all_devices =
      device_map
      |> Map.merge(created_device_map)
      |> Map.drop(stale_failure_ips)

    batch_pins = pin_live_devices(all_devices)

    # Step 6: Build host result records
    {host_results, stats} =
      build_host_results(results, execution_id, all_devices,
        agent_id: reporter_context.reporter_agent_id,
        sweep_group_id: reporter_context.resolved_group_id
      )

    # Step 7: Bulk insert host results. Device availability is written once all batches
    # got here (process_batches/5), from the devices resolved for each.
    case bulk_insert_host_results(host_results) do
      :ok ->
        final_stats =
          stats
          |> Map.put(:devices_created, map_size(created_device_map))
          |> Map.put(:devices_updated, length(known_ips))
          |> Map.put(:aliases_confirmed, aliases_confirmed)
          |> Map.put(:seed_uid_collisions, seed_uid_collisions)

        {:ok, final_stats, {results, all_devices, batch_pins, withheld}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The addresses whose results this batch does not credit to the device it resolved them to:
  # an alias the device holds whose last_seen_at is older than AliasRecency's window,
  # with no answering result. The device's own address always counts, as does any answer.
  defp stale_alias_failure_ips(results, device_map) do
    answered =
      for result <- results, result_available?(result), into: MapSet.new(), do: extract_ip(result)

    results
    |> Enum.flat_map(fn result ->
      ip = extract_ip(result)

      case Map.get(device_map, ip) do
        %{canonical_device_id: uid, attributes: attributes} when is_binary(uid) ->
          if MapSet.member?(answered, ip) or Map.get(attributes, "ip") == ip,
            do: [],
            else: [{ip, uid}]

        _ ->
          []
      end
    end)
    |> Enum.uniq()
    |> AliasRecency.stale_alias_ips()
    |> MapSet.to_list()
  end

  # An unanswered probe is no sighting of the address, so it never confirms or refreshes a
  # detected alias.
  defp answered_detected_aliases(results, resolved) do
    for result <- results,
        result_available?(result),
        ip = extract_ip(result),
        {_record, %DeviceAliasState{} = alias_state} <- [Map.get(resolved, ip)],
        into: %{},
        do: {ip, alias_state}
  end

  defp maybe_confirm_detected_aliases(detected_aliases, execution_id, reporter_context, actor) do
    if expected_reporter?(reporter_context) do
      confirm_detected_aliases(detected_aliases, execution_id, actor)
      map_size(detected_aliases)
    else
      0
    end
  end

  defp confirm_detected_aliases(detected_aliases, execution_id, actor) do
    Enum.each(detected_aliases, fn {ip, alias_state} ->
      metadata = %{"sweep_execution_id" => execution_id, "sweep_ip" => ip}

      case DeviceAliasState.confirm_from_sweep(alias_state, %{metadata: metadata},
             actor: actor,
             return_notifications?: true
           ) do
        {:ok, _confirmed, notifications} ->
          NotificationQueue.notify_after_commit(notifications)

          Logger.debug(
            "SweepResultsIngestor: Confirmed detected alias #{ip} for device #{alias_state.device_id}"
          )

        {:error, reason} ->
          Logger.warning(
            "SweepResultsIngestor: Failed to confirm alias #{ip}: #{inspect(reason)}"
          )
      end
    end)
  end

  defp prefix_promotion_stats(stats) when is_map(stats) do
    %{
      mapper_dispatched: Map.get(stats, :dispatched, 0),
      mapper_suppressed: Map.get(stats, :suppressed, 0),
      mapper_skipped: Map.get(stats, :skipped, 0),
      mapper_failed: Map.get(stats, :failed, 0)
    }
  end

  defp process_mapper_promotions([], _reporter_context, _actor, _mapper_promotion_opts) do
    prefix_promotion_stats(%{})
  end

  defp process_mapper_promotions(
         _results,
         %{expectation: expectation},
         _actor,
         _mapper_promotion_opts
       )
       when expectation in [:unexpected, :unknown] do
    prefix_promotion_stats(%{})
  end

  defp process_mapper_promotions(results, reporter_context, actor, mapper_promotion_opts) do
    ips =
      results
      |> Enum.map(&extract_ip/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    partition = sweep_group_partition(reporter_context.group)

    # Full holder order, as process_batch/4 attributed the result: promotion dispatches
    # mapper discovery by address and records a cooldown on the device; it does not
    # create, merge or confirm an identity.
    device_map =
      DeviceLookup.batch_lookup_by_ip(ips,
        actor: actor,
        include_deleted: true,
        use_cache: false,
        partition: partition
      )

    results
    |> MapperPromotion.promote(
      device_map,
      reporter_context.resolved_group_id,
      reporter_context.reporter_agent_id,
      Keyword.put(mapper_promotion_opts, :actor, actor)
    )
    |> prefix_promotion_stats()
  end

  defp create_available_unknown_devices(_results, [], _group, _actor, partition, opts) do
    clear_seed_uid_collisions(
      partition,
      Keyword.get(opts, :resolved_ips, []),
      Keyword.get(opts, :track_collisions?, false)
    )

    {%{}, 0, []}
  end

  # Only a host inside the group's discovery scope (DiscoveryScope) is seeded as a
  # new device. The rest keep their host results, recorded without a device, exactly
  # as an unavailable unknown host is.
  defp create_available_unknown_devices(results, unknown_ips, group, actor, partition, opts) do
    track_collisions? = Keyword.get(opts, :track_collisions?, false)
    resolved_ips = Keyword.get(opts, :resolved_ips, [])

    answering_unknown_ips =
      results
      |> Enum.filter(fn result ->
        ip = extract_ip(result)
        result_available?(result) and ip in unknown_ips
      end)
      |> Enum.map(&extract_ip/1)
      |> Enum.uniq()

    {seedable_ips, skipped_ips, skip_reason} =
      DiscoveryScope.partition(group, answering_unknown_ips)

    log_unseeded_hosts(group, skipped_ips, skip_reason)

    seedable = MapSet.new(seedable_ips)

    available_unknown_hosts =
      results
      |> Enum.filter(&(result_available?(&1) and MapSet.member?(seedable, extract_ip(&1))))
      |> Enum.reduce(%{}, fn result, acc -> Map.put_new(acc, extract_ip(result), result) end)

    unavailable_unknown_ips = unknown_ips -- Map.keys(available_unknown_hosts)

    clear_seed_uid_collisions(
      partition,
      resolved_ips ++ unavailable_unknown_ips,
      track_collisions?
    )

    if map_size(available_unknown_hosts) == 0 do
      {%{}, 0, []}
    else
      available_unknown_ips = Map.keys(available_unknown_hosts)

      active_existing_map =
        DeviceLookup.batch_lookup_by_ip(available_unknown_ips,
          actor: actor,
          include_deleted: false,
          use_cache: false,
          partition: partition
        )

      clear_seed_uid_collisions(partition, Map.keys(active_existing_map), track_collisions?)

      hosts_to_create = Map.drop(available_unknown_hosts, Map.keys(active_existing_map))

      {withheld, seeds} =
        hosts_to_create
        |> Map.values()
        |> seed_uids(partition, actor)
        |> Enum.split_with(&match?({_result, {:withheld, _uid}}, &1))

      # Created in uid order, the order every other writer locks device rows in, so two
      # transactions seeding overlapping addresses wait on each other instead of deadlocking.
      seed_uid_collisions =
        seeds
        |> Enum.sort_by(&seed_creation_uid/1)
        |> Enum.reduce(0, fn
          {result, plan}, acc when is_map(plan) ->
            acc + commit_seed_plan(result, plan, partition, actor, track_collisions?)

          {result, uid}, acc ->
            acc +
              create_available_unknown_device(result, uid, partition, actor, track_collisions?)
        end)

      created_map =
        DeviceLookup.batch_lookup_by_ip(available_unknown_ips,
          actor: actor,
          include_deleted: true,
          use_cache: false,
          partition: partition
        )

      {created_map, seed_uid_collisions,
       Enum.map(withheld, fn {result, {:withheld, uid}} -> {uid, result} end)}
    end
  end

  defp seed_creation_uid({_result, %{next: uid}}), do: uid
  defp seed_creation_uid({_result, uid}), do: uid

  defp log_unseeded_hosts(_group, [], _reason), do: :ok

  defp log_unseeded_hosts(group, skipped_ips, reason) do
    why =
      case reason do
        :discovery_off -> "the group does not add new devices"
        :outside_static_targets -> "they are outside the group's static targets"
      end

    Logger.info(
      "SweepResultsIngestor: Not adding #{length(skipped_ips)} answering host(s) with no " <>
        "device to inventory for sweep group #{group_label(group)}: #{why}"
    )
  end

  defp group_label(%SweepGroup{name: name, id: id}), do: "#{inspect(name)} (#{id})"
  defp group_label(_group), do: "(unresolved)"

  # Address seeds must not reuse a merged identity or revive a deleted seed after payload
  # retention. Both keep their permanent UID. A durable `_seed_successor` on the address-root
  # tombstone is the only remembered head, so a later sweep does not reread every predecessor.
  # Each attempt still examines at most eight uids. The pointer is lineage, not a merge redirect.
  defp seed_uids([], _partition, _actor), do: []

  defp seed_uids(results, partition, actor) do
    seeds = Enum.map(results, &{&1, address_seed_uid(&1, partition)})
    roots = Enum.map(seeds, &elem(&1, 1))

    with {:ok, rows} <- seed_rows(roots, actor),
         {:ok, merged_away} <- merged_away_uids(roots, actor) do
      Enum.flat_map(seeds, fn {result, root} = seed ->
        row = Map.get(rows, root)
        head = successor_pointer(row)

        cond do
          unseedable?(row) ->
            [{result, {:withheld, root}}]

          head || purged_seed?(row) || MapSet.member?(merged_away, root) ->
            plan = %{root: row, head: head, pins: %{root => seed_pin(row)}}
            choose_seed(result, head || root, rows, plan, actor)

          true ->
            [seed]
        end
      end)
    else
      {:error, reason} ->
        Logger.warning(
          "SweepResultsIngestor: Could not read reserved identities for #{length(seeds)} new sweep " <>
            "seeds; seeding none: #{inspect(reason)}"
        )

        []
    end
  end

  defp seed_rows(uids, actor) do
    Device
    |> Ash.Query.for_read(:read, %{include_deleted: true})
    |> Ash.Query.filter(uid in ^uids)
    |> Ash.Query.select([
      :uid,
      :metadata,
      :identity_revision,
      :identity_purged_at,
      :deleted_at,
      :deleted_reason
    ])
    |> Ash.read(actor: actor, page: [limit: length(uids)])
    |> Page.unwrap()
    |> case do
      {:ok, rows} -> {:ok, Map.new(rows, &{&1.uid, &1})}
      {:error, _reason} = error -> error
    end
  end

  defp successor_pointer(%{metadata: %{"_seed_successor" => uid}})
       when is_binary(uid) and uid != "", do: uid

  defp successor_pointer(_row), do: nil

  # The address of a record its source retired, or that an operator deleted, gets no new seed,
  # before or after the record is purged.
  defp unseedable?(%{deleted_at: deleted, deleted_reason: reason}),
    do: not is_nil(deleted) and reason in unseedable_reasons()

  defp unseedable?(_row), do: false

  defp unseedable_reasons, do: ["source_retired" | Device.operator_delete_reasons()]

  defp purged_seed?(%{identity_purged_at: purged, deleted_at: deleted} = row),
    do: not is_nil(purged) and not is_nil(deleted) and not unseedable?(row)

  defp purged_seed?(_row), do: false

  # Numeric pins validate lineage only; they never authorize restoring a retained or merged
  # row. Capture them with the observed head, before walking, rather than refreshing at commit.
  defp seed_pin(nil), do: :absent
  defp seed_pin(%{identity_revision: revision}), do: revision

  defp choose_seed(result, uid, rows, plan, actor) do
    case walk_seed(uid, rows, plan, actor, @max_seed_uid_attempts) do
      {:ok, plan} ->
        [{result, plan}]

      {:withheld, uid} ->
        [{result, {:withheld, uid}}]

      {:error, reason} ->
        Logger.warning(
          "SweepResultsIngestor: Could not resolve seed uid #{uid} for #{extract_ip(result)}; " <>
            "not seeding it: #{inspect(reason)}"
        )

        []
    end
  end

  defp walk_seed(uid, rows, plan, actor, attempts) do
    with {:ok, rows} <- seed_candidate_rows(uid, rows, actor),
         {:ok, canonical} <- IdentityReconciler.resolve_canonical_device_id(uid, actor) do
      row = Map.get(rows, uid)
      plan = %{plan | pins: Map.put(plan.pins, uid, seed_pin(row))}

      cond do
        unseedable?(row) ->
          {:withheld, uid}

        canonical != uid or purged_seed?(row) ->
          next = Ids.reseeded_device_id(uid)

          if attempts > 1 do
            walk_seed(next, %{}, plan, actor, attempts - 1)
          else
            {:ok, Map.merge(plan, %{next: next, action: :progress, last: uid})}
          end

        is_nil(row) ->
          {:ok, Map.merge(plan, %{next: uid, action: :create})}

        true ->
          {:withheld, uid}
      end
    end
  end

  defp seed_candidate_rows(uid, rows, actor) do
    if Map.has_key?(rows, uid), do: {:ok, rows}, else: seed_rows([uid], actor)
  end

  defp commit_seed_plan(result, plan, partition, actor, track_collisions?) do
    ip = extract_ip(result)

    if plan.action == :progress do
      Logger.warning(
        "SweepResultsIngestor: No free seed uid for #{ip} within " <>
          "#{@max_seed_uid_attempts} uids, the last #{plan.last} remains reserved; not seeding it"
      )
    end

    case Fence.fenced_write(plan.pins, :sweep_seed, fn stale ->
           if MapSet.size(stale) == 0 do
             with :ok <- advance_seed_head(plan) do
               case plan.action do
                 :progress -> {:ok, :advanced}
                 :create -> fenced_provisional_device(result, plan.next, partition, actor)
               end
             end
           else
             {:ok, :withheld}
           end
         end) do
      {:ok, {%Device{}, _stale}} ->
        clear_seed_uid_collisions(partition, [ip], track_collisions?)

        Logger.info(
          "SweepResultsIngestor: Created provisional sweep device #{plan.next} for #{ip}"
        )

        0

      {:ok, {{:existing, existing}, _stale}} ->
        handle_existing_seed(ip, plan.next, partition, existing, track_collisions?)

      {:ok, _} ->
        0

      {:error, reason} ->
        handle_provisional_create_error(ip, plan.next, partition, reason, track_collisions?)
    end
  end

  defp fenced_provisional_device(result, uid, partition, actor) do
    case insert_provisional_device(result, uid, partition, actor) do
      {:existing, device} -> {:ok, {:existing, device}}
      created_or_error -> created_or_error
    end
  end

  # Legacy merge audits may outlive a physically removed root. They still fence creation,
  # but cannot carry a head. Retained roots, including merged roots, carry the head
  # without changing their tombstone or merge redirect.
  defp advance_seed_head(%{root: nil}), do: :ok

  defp advance_seed_head(%{root: root, head: head, next: next}) do
    case Repo.query(
           """
           UPDATE platform.ocsf_devices
           SET metadata = jsonb_set(COALESCE(metadata, '{}'::jsonb), '{_seed_successor}', to_jsonb($2::text), true),
               identity_revision = identity_revision + 1
           WHERE uid = $1 AND identity_revision = $3
             AND metadata->>'_seed_successor' IS NOT DISTINCT FROM $4::text
             AND deleted_at IS NOT NULL
             AND (deleted_reason IS NULL OR NOT (deleted_reason = ANY($5::text[])))
           """,
           [root.uid, next, root.identity_revision, head, unseedable_reasons()]
         ) do
      {:ok, %{num_rows: 1}} -> :ok
      {:ok, %{num_rows: 0}} -> {:error, :identity_fence_stale}
      {:error, reason} -> {:error, reason}
    end
  end

  defp address_seed_uid(result, partition) do
    IdentityReconciler.generate_deterministic_device_id(%{
      agent_id: nil,
      armis_id: nil,
      integration_id: nil,
      netbox_id: nil,
      mac: nil,
      ip: extract_ip(result),
      partition: partition
    })
  end

  # The uids a merge, not an unmerge, names as merged away.
  defp merged_away_uids(uids, actor) do
    MergeAudit
    |> Ash.Query.filter(from_device_id in ^uids and (is_nil(reason) or reason != "unmerge"))
    |> Ash.Query.select([:from_device_id])
    |> Ash.read(actor: actor)
    |> case do
      {:ok, rows} -> {:ok, MapSet.new(rows, & &1.from_device_id)}
      {:error, _reason} = error -> error
    end
  end

  defp create_available_unknown_device(result, uid, partition, actor, track_collisions?) do
    ip = extract_ip(result)

    case insert_provisional_device(result, uid, partition, actor) do
      {:ok, _device} ->
        clear_seed_uid_collisions(partition, [ip], track_collisions?)
        Logger.info("SweepResultsIngestor: Created provisional sweep device #{uid} for #{ip}")
        0

      {:existing, existing} ->
        handle_existing_seed(ip, uid, partition, existing, track_collisions?)

      {:error, reason} ->
        handle_provisional_create_error(ip, uid, partition, reason, track_collisions?)
    end
  end

  defp insert_provisional_device(result, uid, partition, actor) do
    ip = extract_ip(result)
    hostname = normalize_hostname(result["hostname"])

    attrs = %{
      uid: uid,
      ip: ip,
      partition: partition,
      hostname: hostname,
      discovery_sources: ["sweep"],
      # Canonical availability is applied after the device is reloaded through
      # the same expected/configured-source policy as every existing device.
      # Starting fail-closed prevents an unexpected or unattributed reporter
      # from bypassing that policy merely because it discovered a new IP.
      is_available: false,
      metadata: %{
        "identity_state" => "provisional",
        "identity_source" => "sweep_ip_seed",
        "canonical_partition" => partition
      }
    }

    # The seed uid is derived from the address, so a concurrent sweep of the same address (another
    # agent's batch, or the next cycle while this one is still projecting) creates the same uid.
    # A plain INSERT would raise a unique violation, which inside the edge-record ledger
    # transaction aborts that transaction: Ash rolls it back with the failed changeset and the
    # whole batch is lost. Creating on conflict-do-nothing instead waits for the other writer,
    # then returns the row it committed, unchanged: never revived, never overwritten.
    Device
    |> Ash.Changeset.for_create(:create, attrs,
      upsert?: true,
      upsert_identity: :unique_uid,
      upsert_fields: [],
      upsert_condition: Ash.Expr.expr(false),
      return_skipped_upsert?: true
    )
    |> Ash.create(actor: actor, return_notifications?: true)
    |> case do
      {:ok, %Device{__metadata__: %{upsert_skipped: true}} = existing, _notifications} ->
        {:existing, existing}

      {:ok, device, notifications} ->
        NotificationQueue.notify_after_commit(notifications)
        {:ok, device}

      {:error, _reason} = error ->
        error
    end
  end

  # Another writer holds the seed uid. Its row is used as it is: the sweep's address lookup that
  # follows finds it when it is the live device at this address, and a tombstone stays deleted.
  defp handle_existing_seed(ip, uid, partition, existing, track_collisions?) do
    cond do
      not is_nil(existing.deleted_at) ->
        Logger.debug(
          "SweepResultsIngestor: Seed uid #{uid} for #{ip} is held by a deleted device, skipping create"
        )

        0

      {existing.partition, existing.ip} != {partition, ip} ->
        record_seed_uid_collision(ip, uid, partition, existing, track_collisions?)

      true ->
        clear_seed_uid_collisions(partition, [ip], track_collisions?)

        Logger.debug(
          "SweepResultsIngestor: Provisional sweep device already exists for #{ip}, skipping duplicate create"
        )

        0
    end
  end

  # A sweep response is reachability evidence on an address, not identity evidence: when the
  # deterministic seed uid derived from `(partition, ip)` already belongs to a live device that
  # has since moved to a different primary IP, attributing `ip` back to that moved device as an
  # alias would conflate a creation-time UID hash with current address ownership. Instead,
  # surface the collision at warning level and count it once per state change (#5740).
  defp handle_provisional_create_error(ip, uid, partition, reason, track_collisions?) do
    if duplicate_device_conflict?(reason) do
      case live_colliding_device(uid, partition, ip) do
        {:collision, existing} ->
          record_seed_uid_collision(ip, uid, partition, existing, track_collisions?)

        :same_address ->
          clear_seed_uid_collisions(partition, [ip], track_collisions?)

          Logger.debug(
            "SweepResultsIngestor: Provisional sweep device already exists for #{ip}, skipping duplicate create"
          )

          0

        :not_live ->
          Logger.debug(
            "SweepResultsIngestor: Provisional sweep device already exists for #{ip}, skipping duplicate create"
          )

          0
      end
    else
      Logger.warning(
        "SweepResultsIngestor: Failed to create provisional sweep device for #{ip}: #{inspect(reason)}"
      )

      0
    end
  end

  defp live_colliding_device(uid, partition, ip) do
    case Repo.one(
           from(d in Device,
             where: d.uid == ^uid and is_nil(d.deleted_at),
             select: %{
               uid: d.uid,
               ip: d.ip,
               partition: d.partition,
               identity_revision: d.identity_revision
             }
           )
         ) do
      %{ip: existing_ip, partition: existing_partition} = existing
      when {existing_partition, existing_ip} != {partition, ip} ->
        {:collision, existing}

      %{} ->
        :same_address

      nil ->
        :not_live
    end
  rescue
    _ -> :not_live
  end

  defp record_seed_uid_collision(ip, uid, partition, existing, track_collisions?) do
    if seed_uid_collision_state_changed?(partition, ip, existing, track_collisions?) do
      Logger.warning(
        "SweepResultsIngestor: Seed uid #{uid} derived for available unknown host #{ip} " <>
          "(partition #{partition}) collides with live device #{existing.uid} at " <>
          "#{existing.ip || "no primary IP"} (partition #{existing.partition}); leaving #{ip} unseeded"
      )

      :telemetry.execute(
        @seed_uid_collision_event,
        %{count: 1},
        %{
          ip: ip,
          partition: partition,
          seed_uid: uid,
          colliding_device_uid: existing.uid,
          colliding_device_ip: existing.ip,
          colliding_device_partition: existing.partition
        }
      )

      1
    else
      Logger.debug(
        "SweepResultsIngestor: Seed uid #{uid} for #{ip} (partition #{partition}) still " <>
          "collides with live device #{existing.uid} at #{existing.ip || "no primary IP"}, skipping"
      )

      0
    end
  end

  defp seed_uid_collision_state_changed?(partition, ip, existing, true) do
    table = ensure_seed_uid_collision_table()
    key = {partition, ip}
    state = {existing.uid, existing.partition, existing.ip, existing.identity_revision}

    transition_seed_uid_collision_state(table, key, state)
  end

  defp seed_uid_collision_state_changed?(_partition, _ip, _existing, false), do: false

  defp transition_seed_uid_collision_state(table, key, state) do
    case :ets.lookup(table, key) do
      [{^key, ^state}] ->
        false

      [{^key, previous}] ->
        match_spec = [{{key, previous}, [], [{{{:const, key}, {:const, state}}}]}]

        if :ets.select_replace(table, match_spec) == 1 do
          true
        else
          transition_seed_uid_collision_state(table, key, state)
        end

      [] ->
        :ets.insert_new(table, {key, state}) or
          transition_seed_uid_collision_state(table, key, state)
    end
  end

  defp clear_seed_uid_collisions(_partition, [], _track_collisions?), do: :ok
  defp clear_seed_uid_collisions(_partition, _ips, false), do: :ok

  defp clear_seed_uid_collisions(partition, ips, true) do
    case :ets.whereis(@seed_uid_collision_table) do
      :undefined ->
        :ok

      table ->
        Enum.each(ips, fn ip ->
          :ets.delete(table, {partition, ip})
        end)
    end
  end

  defp ensure_seed_uid_collision_table do
    case :ets.whereis(@seed_uid_collision_table) do
      :undefined ->
        parent = self()
        ref = make_ref()

        spawn(fn ->
          result =
            try do
              :ets.new(@seed_uid_collision_table, [
                :named_table,
                :public,
                :set,
                read_concurrency: true,
                write_concurrency: true
              ])
            rescue
              ArgumentError -> :already_exists
            end

          send(parent, {ref, result})

          if result != :already_exists do
            Process.sleep(:infinity)
          end
        end)

        receive do
          {^ref, _} -> @seed_uid_collision_table
        after
          1_000 -> @seed_uid_collision_table
        end

      _tid ->
        @seed_uid_collision_table
    end
  end

  defp sweep_group_partition(%SweepGroup{partition: partition})
       when is_binary(partition) and partition != "",
       do: partition

  defp sweep_group_partition(_group), do: "default"

  defp normalize_hostname(hostname) when is_binary(hostname) do
    case String.trim(hostname) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_hostname(_), do: nil

  @doc false
  def duplicate_device_conflict?(errors) when is_list(errors) do
    Enum.any?(errors, &duplicate_device_conflict?/1)
  end

  def duplicate_device_conflict?(%Ash.Error.Invalid{errors: errors}),
    do: duplicate_device_conflict?(errors)

  def duplicate_device_conflict?(%Ash.Error.Unknown{errors: errors}),
    do: duplicate_device_conflict?(errors)

  def duplicate_device_conflict?(%Postgrex.Error{postgres: postgres}) when is_map(postgres) do
    postgres[:code] == :unique_violation and
      postgres[:constraint] in [@active_ip_unique_constraint, "ocsf_devices_unique_uid_index"]
  end

  def duplicate_device_conflict?(%Ecto.ConstraintError{} = error) do
    duplicate_device_message?(Exception.message(error))
  end

  def duplicate_device_conflict?(%{error: nested}) when not is_nil(nested),
    do: duplicate_device_conflict?(nested)

  def duplicate_device_conflict?(%{field: field} = error) do
    field in [:uid, :ip] or duplicate_device_message?(error_message(error))
  end

  def duplicate_device_conflict?(error) do
    duplicate_device_message?(error_message(error))
  end

  defp duplicate_device_message?(message) when is_binary(message) do
    String.contains?(message, @active_ip_unique_constraint) or
      String.contains?(message, "ocsf_devices_unique_uid_index") or
      String.contains?(message, "has already been taken")
  end

  defp duplicate_device_message?(_message), do: false

  defp error_message(message) when is_binary(message), do: message

  defp error_message(%{__struct__: module} = error) do
    if function_exported?(module, :exception, 1) do
      Exception.message(error)
    else
      inspect(error)
    end
  rescue
    _ -> inspect(error)
  end

  defp error_message(error), do: inspect(error)

  defp extract_ip(result) do
    result["host_ip"]
  end

  @doc false
  def build_host_results(results, execution_id, device_map, context \\ []) do
    agent_id = context[:agent_id]
    sweep_group_id = context[:sweep_group_id]

    initial_stats = %{
      hosts_total: 0,
      hosts_available: 0,
      hosts_failed: 0
    }

    {records, stats} =
      Enum.reduce(results, {[], initial_stats}, fn result, {acc, stats} ->
        ip = extract_ip(result)
        is_available = result_available?(result)
        status = host_status(result, is_available)
        device_id = device_id_for_ip(device_map, ip)

        record =
          build_host_record(
            result,
            execution_id,
            ip,
            status,
            device_id,
            {agent_id, sweep_group_id}
          )

        updated_stats = update_host_stats(stats, is_available)

        {[record | acc], updated_stats}
      end)

    {Enum.reverse(records), stats}
  end

  defp result_available?(result) do
    result["available"] == true || icmp_available?(result) || tcp_available?(result)
  end

  defp icmp_available?(result) do
    case result_icmp_status(result) do
      status when is_map(status) -> status["available"] == true
      _ -> result["icmp_available"] == true || result["icmpAvailable"] == true
    end
  end

  defp result_icmp_status(result), do: result["icmp_status"] || result["icmpStatus"]

  defp tcp_available?(result), do: open_ports(result) != []

  defp host_status(_result, true), do: :available
  defp host_status(result, false), do: if(result["error"], do: :error, else: :unavailable)

  defp device_id_for_ip(device_map, ip) do
    case Map.get(device_map, ip) do
      nil -> nil
      device_record -> device_record.canonical_device_id
    end
  end

  defp build_host_record(result, execution_id, ip, status, device_id, {agent_id, sweep_group_id}) do
    # DB connection's search_path determines the schema
    %{
      id: Ash.UUIDv7.generate(),
      execution_id: execution_id,
      ip: ip,
      hostname: result["hostname"],
      status: status,
      response_time_ms: response_time_ms(result),
      open_ports: open_ports(result),
      scanned_ports: PortCoverage.scanned_ports(result),
      sweep_modes_results: build_modes_results(result),
      device_id: device_id,
      agent_id: agent_id,
      sweep_group_id: sweep_group_id,
      error_message: result["error"],
      inserted_at: DateTime.utc_now()
    }
  end

  defp response_time_ms(result) do
    # Try multiple field names for response time (different Go structs use different names)
    raw_value =
      result["icmp_response_time_ns"] ||
        result["icmpResponseTimeNs"] ||
        result["response_time"]

    case parse_integer(raw_value) do
      nil -> nil
      0 -> nil
      # Round up to at least 1ms for any non-zero response time
      # Sub-millisecond times (common for local subnet) would otherwise become 0
      value when value < 1_000_000 -> 1
      value -> div(value, 1_000_000)
    end
  end

  defp open_ports(result) do
    ports_from_port_results =
      case port_results(result) do
        nil ->
          []

        port_results when is_list(port_results) ->
          port_results
          |> Enum.filter(fn pr -> pr["available"] == true end)
          |> Enum.map(fn pr -> pr["port"] end)

        _ ->
          []
      end

    ports_from_tcp_open_fields = tcp_open_ports(result)

    (ports_from_port_results ++ ports_from_tcp_open_fields)
    |> Enum.map(&parse_integer/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.filter(&valid_port?/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp port_results(result) do
    result["port_results"] || result["port_scan_results"] || result["portScanResults"]
  end

  defp tcp_open_ports(result) do
    case result["tcp_ports_open"] || result["tcpPortsOpen"] do
      ports when is_list(ports) -> ports
      _ -> []
    end
  end

  defp parse_integer(value) when is_integer(value), do: value

  defp parse_integer(value) when is_binary(value) do
    case Integer.parse(value) do
      {parsed, ""} -> parsed
      _ -> nil
    end
  end

  defp parse_integer(_), do: nil

  defp valid_port?(port) when is_integer(port), do: port >= 1 and port <= 65_535

  defp update_host_stats(stats, is_available) do
    %{
      stats
      | hosts_total: stats.hosts_total + 1,
        hosts_available: stats.hosts_available + if(is_available, do: 1, else: 0),
        hosts_failed: stats.hosts_failed + if(is_available, do: 0, else: 1)
    }
  end

  defp build_modes_results(result) do
    modes =
      case requested_sweep_modes(result) do
        [] -> observed_sweep_modes(result)
        requested -> requested
      end

    Enum.reduce(modes, %{}, fn mode, acc ->
      {key, status} = sweep_mode_result(result, mode)
      Map.put(acc, key, status)
    end)
  end

  defp requested_sweep_modes(result) do
    result
    |> sweep_modes()
    |> Enum.map(&normalize_sweep_mode/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp sweep_modes(result) do
    case result["sweep_modes"] || result["sweepModes"] do
      modes when is_list(modes) -> modes
      _ -> []
    end
  end

  defp normalize_sweep_mode(mode) when mode in ["icmp", :icmp], do: "icmp"

  defp normalize_sweep_mode(mode) when mode in ["tcp", :tcp, "tcp_connect", :tcp_connect],
    do: "tcp"

  defp normalize_sweep_mode(_mode), do: nil

  defp observed_sweep_modes(result) do
    []
    |> maybe_observed_mode("icmp", icmp_observed?(result))
    |> maybe_observed_mode("tcp", tcp_observed?(result))
  end

  defp maybe_observed_mode(modes, mode, true), do: modes ++ [mode]
  defp maybe_observed_mode(modes, _mode, false), do: modes

  defp icmp_observed?(result) do
    is_map(result_icmp_status(result)) or Map.has_key?(result, "icmp_available") or
      Map.has_key?(result, "icmpAvailable") or legacy_icmp_success?(result)
  end

  defp tcp_observed?(result) do
    case port_results(result) do
      ports when is_list(ports) and ports != [] ->
        true

      _ ->
        has_tcp_open_ports_field?(result) or open_ports(result) != []
    end
  end

  defp has_tcp_open_ports_field?(result) do
    Map.has_key?(result, "tcp_ports_open") or Map.has_key?(result, "tcpPortsOpen")
  end

  defp sweep_mode_result(result, "icmp") do
    icmp_status = result_icmp_status(result)

    status =
      cond do
        icmp_available?(result) -> "success"
        is_map(icmp_status) -> "failed"
        legacy_icmp_success?(result) -> "success"
        true -> "no_response"
      end

    {"icmp", status}
  end

  defp sweep_mode_result(result, "tcp") do
    status = if Enum.empty?(open_ports(result)), do: "no_response", else: "success"

    {"tcp", status}
  end

  defp legacy_icmp_success?(result) do
    result_available?(result) and response_time_ms(result) != nil and
      Enum.empty?(open_ports(result))
  end

  @doc false
  def bulk_insert_host_results([]), do: :ok

  @doc false
  def bulk_insert_host_results(records) do
    # DB connection's search_path determines the schema
    # Insert records with ON CONFLICT handling that preserves non-zero response_time_ms
    #
    # The response_time_ms preservation uses: COALESCE(NULLIF(EXCLUDED.response_time_ms, 0), existing)
    # - If new value is 0: NULLIF returns NULL, COALESCE falls back to existing
    # - If new value is non-zero: NULLIF returns it, COALESCE uses the new value
    # - This prevents sweep results with 0ms from overwriting valid response times
    #
    # scanned_ports accumulates across progress batches: a port attempted in an
    # earlier batch was still attempted, even if this batch's payload didn't
    # cover it. open_ports keeps replace semantics: a port that closed between
    # batches must stop being open. agent_id/sweep_group_id use COALESCE so a
    # later batch lacking reporter context cannot null out identity that an
    # earlier batch established.
    on_conflict_query =
      from(r in SweepHostResult,
        update: [
          set: [
            hostname: fragment("EXCLUDED.hostname"),
            status: fragment("EXCLUDED.status"),
            response_time_ms:
              fragment(
                "COALESCE(NULLIF(EXCLUDED.response_time_ms, 0), ?)",
                r.response_time_ms
              ),
            open_ports: fragment("EXCLUDED.open_ports"),
            scanned_ports:
              fragment(
                "ARRAY(SELECT DISTINCT u FROM unnest(COALESCE(?, '{}'::bigint[]) || COALESCE(EXCLUDED.scanned_ports, '{}'::bigint[])) AS u ORDER BY u)",
                r.scanned_ports
              ),
            sweep_modes_results: fragment("EXCLUDED.sweep_modes_results"),
            device_id: fragment("EXCLUDED.device_id"),
            agent_id: fragment("COALESCE(EXCLUDED.agent_id, ?)", r.agent_id),
            sweep_group_id: fragment("COALESCE(EXCLUDED.sweep_group_id, ?)", r.sweep_group_id),
            error_message: fragment("EXCLUDED.error_message")
          ]
        ]
      )

    {count, _} =
      Repo.insert_all(
        SweepHostResult,
        dedupe_host_results(records),
        on_conflict: on_conflict_query,
        conflict_target: [:execution_id, :ip],
        returning: false
      )

    Logger.debug(
      "SweepResultsIngestor: Inserted #{count} host results (preserving non-zero response times)"
    )

    :ok
  rescue
    e ->
      raise_in_transaction!(e, __STACKTRACE__)
      Logger.error("SweepResultsIngestor: Failed to insert host results: #{inspect(e)}")
      {:error, e}
  end

  # One row per (execution_id, ip), in that key order. A batch that reports an address twice
  # would otherwise make Postgres refuse the whole INSERT (an ON CONFLICT DO UPDATE cannot
  # affect a row twice), and two concurrent batches inserting overlapping keys in different
  # orders can deadlock on the unique index. An answered result wins over one that did not
  # answer, and otherwise the later one wins.
  @doc false
  def dedupe_host_results(records) do
    records
    |> Enum.with_index()
    |> Enum.group_by(fn {record, _index} -> {record.execution_id, record.ip} end)
    |> Enum.sort_by(fn {key, _rows} -> key end)
    |> Enum.map(fn {_key, rows} ->
      {record, _index} =
        Enum.max_by(rows, fn {record, index} -> {record.status == :available, index} end)

      record
    end)
  end

  # Inside a transaction (the edge-record ledger transaction) a failed statement has aborted the
  # whole transaction: nothing after it can run, so logging the error and carrying on only
  # fails a later statement under a misleading cause. Raise it instead, so the record is
  # redelivered whole. Outside a transaction each statement stands alone and the caller's
  # best-effort handling applies.
  defp raise_in_transaction!(error, stacktrace) do
    if Repo.in_transaction?(), do: reraise(error, stacktrace), else: :ok
  end

  # Default threshold: require 2 consecutive failures before marking unavailable
  @unavailable_threshold 2

  # `batches` are each batch's results with the devices resolved for it.
  #
  # Inside a transaction (the edge-record ledger transaction) every row lock below is held until
  # it commits, and concurrent ingests for one agent share per-agent rows and devices. Each
  # ingest therefore locks in one order, the same for all of them:
  #
  #   1. every per-agent availability row of the ingest, in (device_uid, agent_id) order
  #      (bulk_upsert_agent_availability/1);
  #   2. then every device row observed, in uid order (lock_observed_devices/1);
  #   3. then the status writes and the resolution, which touch only rows already held.
  #
  # Taking 1 and 2 per batch of @batch_size results instead had two ingests whose overlapping
  # hosts fell into different batches each hold rows the other needed next, and deadlock on the
  # availability unique index.
  defp update_device_availability(
         batches,
         pins,
         execution_id,
         reporter_context,
         actor,
         retry \\ nil
       )

  defp update_device_availability([], _pins, _execution_id, _reporter_context, _actor, _retry),
    do: :ok

  defp update_device_availability(batches, pins, execution_id, reporter_context, actor, retry) do
    availability_timestamp = (retry && retry[:availability_timestamp]) || utc_now_usec()
    status_timestamp = DateTime.truncate(availability_timestamp, :second)
    availability_policy = availability_policy(reporter_context)
    outer_in_transaction? = Repo.in_transaction?()

    # Lock-free freshness check and its one re-resolution, both before Step 1, so a
    # transition that already committed does not write a stale row to
    # device_agent_availability, and no availability row is locked after a device row.
    {original_batches, retried_batches, pins} =
      fresh_for_upsert(batches, pins, reporter_context, actor, not is_nil(retry))

    write_batches = original_batches ++ retried_batches

    accepted_observations =
      write_batches
      |> upsert_agent_availability(execution_id, reporter_context, availability_timestamp)
      |> reclaim_owned_observations(retry, execution_id, reporter_context, write_batches)

    run_test_hook(:sweep_results_ingestor_before_fenced_write)

    lock_observed_devices(accepted_observations)

    {lock_stale, all_pins} =
      apply_fenced_observations(
        accepted_observations,
        write_batches,
        pins,
        reporter_context,
        availability_policy,
        availability_timestamp,
        status_timestamp,
        actor,
        outer_in_transaction?,
        restore?: true
      )

    {_fresh, lock_stale_original} = split_batches_by_stale(original_batches, lock_stale)
    {_fresh, lock_stale_retried} = split_batches_by_stale(retried_batches, lock_stale)
    abandon_entries(lock_stale_retried, all_pins)

    # Inside an outer transaction we must not acquire new device_agent_availability row
    # locks after holding ocsf_devices locks. Re-resolve once and reuse observations that
    # are already owned and locked in this transaction; abandon only targets that would
    # need new locks, fail attribution checks, or transition a second time.
    if outer_in_transaction? do
      retry_lock_stale_in_transaction(
        lock_stale_original,
        all_pins,
        accepted_observations,
        reporter_context,
        availability_policy,
        availability_timestamp,
        status_timestamp,
        actor
      )
    else
      retry_lock_stale_entries(
        lock_stale_original,
        all_pins,
        accepted_observations,
        execution_id,
        reporter_context,
        actor,
        availability_timestamp
      )
    end

    :ok
  end

  defp apply_fenced_observations(
         accepted_observations,
         write_batches,
         pins,
         reporter_context,
         availability_policy,
         availability_timestamp,
         status_timestamp,
         actor,
         outer_in_transaction?,
         opts
       ) do
    accepted_uids = accepted_observations |> Enum.map(& &1.device_uid) |> Enum.uniq()

    changed_uid_set =
      accepted_uids
      |> canonical_authorized_observation_uids(availability_policy)
      |> MapSet.new()

    changed_uids = Enum.filter(accepted_uids, &MapSet.member?(changed_uid_set, &1))

    available_uids =
      accepted_observations
      |> observation_uids_for_status(true)
      |> Enum.filter(&MapSet.member?(changed_uid_set, &1))

    unavailable_uids =
      accepted_observations
      |> observation_uids_for_status(false)
      |> Enum.filter(&MapSet.member?(changed_uid_set, &1))

    all_pins =
      if Keyword.get(opts, :restore?, true) do
        # Before the status updates, which write only live records: a restored device takes
        # the sighting, and an unrestored tombstone is left exactly as it was. Only an answer
        # restores a deleted device: a sweep that finds the address down is no evidence that
        # the device is back, so it stays deleted. Only UIDs that were NOT live at pin time
        # are candidates for restore, so a device concurrently deleted after pinning is caught
        # by the fence instead of restored, and a restored device's BumpIdentityRevision
        # cannot trip its own fence.
        unpinned_available_uids = Enum.reject(available_uids, &Map.has_key?(pins, &1))
        restore_deleted_devices(unpinned_available_uids, actor)
        restored_pins = Fence.pin_batch(unpinned_available_uids, include_deleted: false)
        Map.merge(restored_pins, pins)
      else
        pins
      end

    # Every accepted live device is fenced, whatever this reporter's authorization: the
    # merged resolution below writes it too.
    write_pins = Map.take(all_pins, accepted_uids)
    pinned? = &Map.has_key?(write_pins, &1)

    fenced_result =
      fenced_device_availability_write(
        write_pins,
        %{
          batches: write_batches,
          available_uids: Enum.filter(available_uids, pinned?),
          unavailable_uids: Enum.filter(unavailable_uids, pinned?),
          changed_uids: Enum.filter(changed_uids, pinned?),
          reporter_context: reporter_context,
          availability_timestamp: availability_timestamp,
          status_timestamp: status_timestamp,
          availability_policy: availability_policy
        },
        outer_in_transaction?
      )

    lock_stale =
      case fenced_result do
        {:ok, stale} -> stale
        :error -> MapSet.new()
      end

    {lock_stale, all_pins}
  end

  defp pin_live_devices(all_devices) when map_size(all_devices) == 0, do: %{}

  defp pin_live_devices(all_devices) do
    all_devices
    |> Map.values()
    |> Enum.map(& &1.canonical_device_id)
    |> Fence.pin_batch(include_deleted: false)
  end

  # Returns the batches still fresh, split into those as first resolved and those
  # re-resolved here, with the pins of both. Stale entries are re-resolved once; a
  # re-resolved entry that is stale again is abandoned.
  defp fresh_for_upsert([], _pins, _reporter_context, _actor, _retried?), do: {[], [], %{}}

  defp fresh_for_upsert(batches, pins, reporter_context, actor, retried?) do
    run_test_hook(:sweep_results_ingestor_after_pin)

    {stale_uids, merged_uids, pins_with_newly_live} = pre_upsert_stale_uids(batches, pins)
    {fresh_batches, stale_entries} = split_batches_by_stale(batches, stale_uids)
    fresh_pins = Map.drop(pins_with_newly_live, MapSet.to_list(stale_uids))
    record_unpinned_merged_skips(stale_entries, merged_uids)

    if retried? do
      abandon_entries(stale_entries, pins_with_newly_live)
      {[], fresh_batches, fresh_pins}
    else
      {retry_batches, retry_pins} =
        re_resolve_stale_entries(stale_entries, pins_with_newly_live, reporter_context, actor)

      {[], retried_batches, retried_pins} =
        fresh_for_upsert(retry_batches, retry_pins, reporter_context, actor, true)

      {fresh_batches, retried_batches, Map.merge(retried_pins, fresh_pins)}
    end
  end

  # A pinned device whose identity moved is stale. A device that was not live at pin time
  # but is now live is pinned immediately so it cannot escape write_pins/fenced_write
  # (for example on a failed probe or unauthorized reporter). An unpinned device that is
  # now merged away or missing is stale; any other unpinned device remains a tombstone
  # for restore_deleted_devices/2.
  defp pre_upsert_stale_uids(batches, pins) do
    unpinned_uids =
      batches
      |> batch_device_uids()
      |> Enum.reject(&Map.has_key?(pins, &1))

    newly_live_pins =
      if unpinned_uids == [] do
        %{}
      else
        Fence.pin_batch(unpinned_uids, include_deleted: false)
      end

    pins_with_newly_live = Map.merge(pins, newly_live_pins)
    remaining_unpinned = Enum.reject(unpinned_uids, &Map.has_key?(newly_live_pins, &1))
    current = Fence.pin_batch(Map.keys(pins_with_newly_live) ++ remaining_unpinned)

    moved =
      Enum.reduce(pins_with_newly_live, MapSet.new(), fn {uid, pinned}, stale ->
        case Map.get(current, uid, :absent) do
          ^pinned ->
            stale

          observed ->
            Fence.report_stale(:sweep_results_ingestor, uid, pinned, observed)
            MapSet.put(stale, uid)
        end
      end)

    {vanished, merged} =
      Enum.reduce(remaining_unpinned, {MapSet.new(), MapSet.new()}, fn uid, {vanished, merged} ->
        case Map.get(current, uid, :absent) do
          :merged -> {MapSet.put(vanished, uid), MapSet.put(merged, uid)}
          :absent -> {MapSet.put(vanished, uid), merged}
          _restorable -> {vanished, merged}
        end
      end)

    {MapSet.union(moved, vanished), merged, pins_with_newly_live}
  end

  defp batch_device_uids(batches) do
    batches
    |> Enum.flat_map(fn {_results, device_map} ->
      Enum.map(Map.values(device_map), & &1.canonical_device_id)
    end)
    |> Enum.uniq()
  end

  # A merged-away device an answering sweep reached is never restored (#4617), and the
  # skip is recorded as restore_deleted_devices/2 records it.
  defp record_unpinned_merged_skips(stale_entries, merged_uids) do
    stale_entries
    |> Enum.filter(fn {result, record} ->
      MapSet.member?(merged_uids, record.canonical_device_id) and result_available?(result)
    end)
    |> Enum.map(fn {_result, record} -> %{uid: record.canonical_device_id} end)
    |> Enum.uniq()
    |> record_restore_skips("merged-away", @merged_restore_skipped_event)
  end

  defp split_batches_by_stale(batches, stale_uids) do
    if MapSet.size(stale_uids) == 0 do
      {batches, []}
    else
      {fresh_batches, stale_entries} =
        Enum.reduce(batches, {[], []}, fn {results, device_map}, {acc_batches, acc_stale} ->
          {fresh_results, batch_stale} =
            Enum.reduce(results, {[], acc_stale}, fn result, {res_acc, stale_acc} ->
              ip = extract_ip(result)
              record = Map.get(device_map, ip)
              uid = record && record.canonical_device_id

              if is_binary(uid) and MapSet.member?(stale_uids, uid) do
                {res_acc, [{result, record} | stale_acc]}
              else
                {[result | res_acc], stale_acc}
              end
            end)

          fresh_device_map =
            Map.reject(device_map, fn {_ip, record} ->
              MapSet.member?(stale_uids, record.canonical_device_id)
            end)

          {[{Enum.reverse(fresh_results), fresh_device_map} | acc_batches], batch_stale}
        end)

      {Enum.reverse(fresh_batches), Enum.reverse(stale_entries)}
    end
  end

  # A lock-time retry repeats the upsert, which rejects a repeated failure of this
  # execution (availability_on_conflict_query/0). Reclaim only a failed row accepted by
  # the first pass whose persisted failure status and attribution still match a failed
  # observation retained by the retry.
  defp reclaim_owned_observations(
         accepted,
         %{owned_failed_ids: [_ | _] = owned_failed_ids},
         execution_id,
         reporter_context,
         batches
       ) do
    execution_uuid = valid_uuid_or_nil(execution_id)
    agent_id = reporter_context.reporter_agent_id
    group_uuid = valid_uuid_or_nil(reporter_context.resolved_group_id)
    accepted_uids = MapSet.new(accepted, & &1.device_uid)

    failed_target_uids =
      batches
      |> results_by_device_uid()
      |> Enum.reject(fn {uid, _results} -> MapSet.member?(accepted_uids, uid) end)
      |> Enum.filter(fn {_uid, results} ->
        results != [] and Enum.all?(results, &(not result_available?(&1)))
      end)
      |> Enum.map(&elem(&1, 0))

    if is_nil(execution_uuid) or agent_id in [nil, ""] or failed_target_uids == [] do
      accepted
    else
      query =
        from(a in DeviceAgentAvailability,
          where:
            a.id in ^owned_failed_ids and a.execution_id == ^execution_uuid and
              a.agent_id == ^agent_id and a.is_available == false and
              a.device_uid in ^failed_target_uids,
          select: %{id: a.id, device_uid: a.device_uid, is_available: a.is_available}
        )

      query =
        if is_nil(group_uuid) do
          where(query, [a], is_nil(a.sweep_group_id))
        else
          where(query, [a], a.sweep_group_id == ^group_uuid)
        end

      accepted ++ Repo.all(query)
    end
  end

  defp reclaim_owned_observations(accepted, _retry, _execution_id, _reporter_context, _batches),
    do: accepted

  defp results_by_device_uid(batches) do
    Enum.reduce(batches, %{}, fn {results, device_map}, acc ->
      Enum.reduce(results, acc, fn result, inner ->
        case device_id_for_ip(device_map, extract_ip(result)) do
          uid when is_binary(uid) -> Map.update(inner, uid, [result], &[result | &1])
          _ -> inner
        end
      end)
    end)
  end

  defp fenced_device_availability_write(write_pins, ctx, outer_in_transaction?, attempt \\ 1)

  defp fenced_device_availability_write(write_pins, _ctx, _outer_in_transaction?, _attempt)
       when map_size(write_pins) == 0, do: {:ok, MapSet.new()}

  defp fenced_device_availability_write(write_pins, ctx, outer_in_transaction?, attempt) do
    case Fence.fenced_write(write_pins, :sweep_results_ingestor, fn stale ->
           fresh_available_uids = Enum.reject(ctx.available_uids, &MapSet.member?(stale, &1))
           fresh_unavailable_uids = Enum.reject(ctx.unavailable_uids, &MapSet.member?(stale, &1))
           fresh_changed_uids = Enum.reject(ctx.changed_uids, &MapSet.member?(stale, &1))
           {fresh_batches, _} = split_batches_by_stale(ctx.batches, stale)

           if fresh_changed_uids != [] do
             recovered_rows =
               update_device_statuses_available(
                 fresh_available_uids,
                 ctx.status_timestamp,
                 ctx.availability_policy
               )

             promoted_ip_uids =
               promote_swept_primary_ips(
                 fresh_batches,
                 fresh_available_uids,
                 ctx.reporter_context,
                 ctx.availability_timestamp,
                 ctx.status_timestamp
               )

             down_rows =
               update_device_statuses_with_hysteresis(
                 fresh_unavailable_uids,
                 ctx.status_timestamp,
                 ctx.reporter_context.group,
                 ctx.availability_policy
               )

             # Publish the returned identities once the transaction commits; the merged
             # resolver publishes the availability transitions.
             invalidated_uids =
               Enum.uniq(
                 Enum.map(recovered_rows ++ down_rows, fn [uid | _state] -> uid end) ++
                   promoted_ip_uids
               )

             if invalidated_uids != [] do
               NotificationQueue.after_commit(fn ->
                 DevicePubSub.broadcast_invalidated(invalidated_uids)
               end)
             end

             maybe_add_sweep_source(fresh_changed_uids)
           end

           # Merged availability: resolve only devices whose freshness this fenced
           # transaction established while their ocsf_devices locks are still held.
           fresh_uids =
             write_pins
             |> Map.keys()
             |> Enum.reject(&MapSet.member?(stale, &1))

           _ = Availability.resolve_devices(fresh_uids)

           {:ok, :ok}
         end) do
      {:ok, {:ok, stale}} ->
        {:ok, stale}

      {:error, reason} ->
        if outer_in_transaction? and is_exception(reason) do
          raise reason
        end

        Logger.error(
          "SweepResultsIngestor: Fenced device availability write failed: #{inspect(reason)}"
        )

        :error
    end
  rescue
    error in [Postgrex.Error] ->
      if not outer_in_transaction? and match?(%{postgres: %{code: :deadlock_detected}}, error) and
           attempt < @status_update_attempts do
        Logger.info(
          "SweepResultsIngestor: fenced device availability write deadlocked; retrying " <>
            "(attempt #{attempt + 1} of #{@status_update_attempts}): #{inspect(error)}"
        )

        fenced_device_availability_write(write_pins, ctx, outer_in_transaction?, attempt + 1)
      else
        reraise error, __STACKTRACE__
      end
  end

  defp retry_lock_stale_in_transaction(
         [],
         _pins,
         _accepted,
         _reporter_context,
         _availability_policy,
         _availability_timestamp,
         _status_timestamp,
         _actor
       ),
       do: :ok

  defp retry_lock_stale_in_transaction(
         stale_entries,
         pins,
         accepted_observations,
         reporter_context,
         availability_policy,
         availability_timestamp,
         status_timestamp,
         actor
       ) do
    {retry_batches, retry_pins} =
      re_resolve_stale_entries(stale_entries, pins, reporter_context, actor)

    withheld_uids =
      MapSet.new(stale_entries, fn {_result, record} -> record.canonical_device_id end)

    accepted_by_uid = Map.new(accepted_observations, &{&1.device_uid, &1})
    by_uid = results_by_device_uid(retry_batches)

    unowned_uids =
      retry_batches
      |> batch_device_uids()
      |> Enum.reject(fn uid ->
        results = Map.get(by_uid, uid, [])
        retry_available? = Enum.any?(results, &result_available?/1)

        results != [] and MapSet.member?(withheld_uids, uid) and
          Map.has_key?(retry_pins, uid) and
          match?(%{is_available: ^retry_available?}, Map.get(accepted_by_uid, uid))
      end)
      |> MapSet.new()

    {reusable_batches, unowned_entries} = split_batches_by_stale(retry_batches, unowned_uids)
    abandon_entries(unowned_entries, retry_pins)

    reusable_pins = Map.drop(retry_pins, MapSet.to_list(unowned_uids))

    {[], fresh_batches, fresh_pins} =
      fresh_for_upsert(reusable_batches, reusable_pins, reporter_context, actor, true)

    fresh_uids = fresh_batches |> batch_device_uids() |> MapSet.new()

    reusable_observations =
      Enum.filter(accepted_observations, &MapSet.member?(fresh_uids, &1.device_uid))

    if reusable_observations != [] do
      {second_stale, second_pins} =
        apply_fenced_observations(
          reusable_observations,
          fresh_batches,
          fresh_pins,
          reporter_context,
          availability_policy,
          availability_timestamp,
          status_timestamp,
          actor,
          true,
          restore?: false
        )

      {_still_fresh, abandoned} = split_batches_by_stale(fresh_batches, second_stale)
      abandon_entries(abandoned, second_pins)
    end

    :ok
  end

  defp retry_lock_stale_entries(
         [],
         _pins,
         _accepted,
         _execution_id,
         _reporter_context,
         _actor,
         _availability_timestamp
       ),
       do: :ok

  defp retry_lock_stale_entries(
         stale_entries,
         pins,
         accepted_observations,
         execution_id,
         reporter_context,
         actor,
         availability_timestamp
       ) do
    stale_uids = MapSet.new(stale_entries, fn {_result, record} -> record.canonical_device_id end)

    owned_failed_ids =
      for %{id: id, device_uid: uid, is_available: false} <- accepted_observations,
          MapSet.member?(stale_uids, uid),
          do: id

    {retry_batches, retry_pins} =
      re_resolve_stale_entries(stale_entries, pins, reporter_context, actor)

    update_device_availability(
      retry_batches,
      retry_pins,
      execution_id,
      reporter_context,
      actor,
      %{owned_failed_ids: owned_failed_ids, availability_timestamp: availability_timestamp}
    )
  end

  defp abandon_entries([], _pins), do: :ok

  defp abandon_entries(stale_entries, pins) do
    stale_entries
    |> Map.new(fn {_result, record} ->
      uid = record.canonical_device_id
      {uid, Map.get(pins, uid, :absent)}
    end)
    |> Fence.abandon(:sweep_results_ingestor)
  end

  # Returns the re-resolved entries as one batch, with live pins for its devices. An
  # entry whose device was pinned live follows a merge to its survivor in the sweep's
  # partition; one first resolved to a tombstone does not (#4617). A re-resolution that
  # reaches no live device is dropped.
  defp re_resolve_stale_entries([], _pins, _reporter_context, _actor), do: {[], %{}}

  defp re_resolve_stale_entries(stale_entries, pins, reporter_context, actor) do
    partition = sweep_group_partition(reporter_context.group)
    stale_results = Enum.map(stale_entries, &elem(&1, 0))

    fresh_lookup =
      stale_results
      |> Enum.map(&extract_ip/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> DeviceLookup.batch_resolve_by_ip(
        actor: actor,
        include_deleted: true,
        use_cache: false,
        partition: partition
      )

    resolved =
      Enum.reduce(stale_entries, %{}, fn {result, stale_record}, acc ->
        ip = extract_ip(result)
        redirect? = Map.has_key?(pins, stale_record.canonical_device_id)

        if is_nil(ip) or Map.has_key?(acc, ip) do
          acc
        else
          record =
            resolve_stale_ip_record(ip, stale_record, fresh_lookup, partition, redirect?, actor)

          if record, do: Map.put(acc, ip, record), else: acc
        end
      end)

    resolved = Map.drop(resolved, stale_alias_failure_ips(stale_results, resolved))
    resolved_uids = resolved |> Map.values() |> Enum.map(& &1.canonical_device_id) |> Enum.uniq()
    live_pins = Fence.pin_batch(resolved_uids, include_deleted: false)

    resolved_uids
    |> Enum.reject(&Map.has_key?(live_pins, &1))
    |> Fence.pin_batch()
    |> Fence.take_retained(:sweep_results_ingestor)

    device_map =
      Map.filter(resolved, fn {_ip, record} ->
        Map.has_key?(live_pins, record.canonical_device_id)
      end)

    case Enum.filter(stale_results, &Map.has_key?(device_map, extract_ip(&1))) do
      [] -> {[], %{}}
      retry_results -> {[{retry_results, device_map}], live_pins}
    end
  end

  defp resolve_stale_ip_record(ip, stale_record, fresh_lookup, partition, redirect?, actor) do
    record =
      case Map.get(fresh_lookup, ip) do
        {fresh_record, _detected_alias} -> fresh_record
        nil -> nil
      end

    uid = (record || stale_record).canonical_device_id
    canonical_uid = if redirect?, do: Resolver.follow_canonical_device_id(uid, actor), else: uid

    if canonical_uid == uid do
      record
    else
      load_canonical_record(canonical_uid, partition, actor)
    end
  end

  defp load_canonical_record(uid, partition, actor) do
    case Device.get_by_uid(uid, true, actor: actor) do
      {:ok, %Device{partition: ^partition} = device} ->
        %{canonical_device_id: device.uid, attributes: maybe_put_string(%{}, "ip", device.ip)}

      _ ->
        nil
    end
  end

  # Test-only barrier between pinning and the fenced write
  # (Application env :identity_fence_test_hooks). Production leaves it unset.
  defp run_test_hook(event) do
    case Application.get_env(:serviceradar_core, :identity_fence_test_hooks) do
      %{^event => fun} when is_function(fun, 0) -> fun.()
      _ -> :ok
    end
  end

  # Step 2 of update_device_availability/6 includes tombstones because a restore
  # can lock them before the fence runs. Without an outer transaction this lock
  # would expire immediately, so the fence locks the pinned rows for the write.
  defp lock_observed_devices(observations) do
    device_uids = observations |> Enum.map(& &1.device_uid) |> Enum.uniq()

    if device_uids != [] and Repo.in_transaction?() do
      Repo.query!(
        "SELECT uid FROM ocsf_devices WHERE uid = ANY($1) ORDER BY uid FOR NO KEY UPDATE",
        [device_uids]
      )
    end

    :ok
  end

  defp upsert_agent_availability(
         _batches,
         _execution_id,
         %{reporter_agent_id: agent_id},
         _timestamp
       )
       when agent_id in [nil, ""] do
    []
  end

  defp upsert_agent_availability(batches, execution_id, reporter_context, timestamp) do
    agent_id = reporter_context.reporter_agent_id
    agent_name = agent_display_name(agent_id)

    batches
    |> Enum.flat_map(fn {results, device_map} ->
      results
      |> Enum.map(
        &build_agent_availability_record(
          &1,
          device_map,
          execution_id,
          reporter_context,
          agent_name,
          timestamp
        )
      )
      |> Enum.reject(&is_nil/1)
    end)
    |> bulk_upsert_agent_availability()
  end

  defp build_agent_availability_record(
         result,
         device_map,
         execution_id,
         reporter_context,
         agent_name,
         fallback_timestamp
       ) do
    ip = extract_ip(result)
    device_uid = device_id_for_ip(device_map, ip)

    if is_nil(device_uid) do
      nil
    else
      now = utc_now_usec()

      %{
        id: Ash.UUIDv7.generate(),
        device_uid: device_uid,
        agent_id: reporter_context.reporter_agent_id,
        agent_name: agent_name,
        is_available: result_available?(result),
        checked_at: result_checked_at(result, fallback_timestamp),
        response_time_ms: response_time_ms(result),
        open_ports: open_ports(result),
        sweep_modes_results: build_modes_results(result),
        sweep_group_id: reporter_context.resolved_group_id,
        execution_id: valid_uuid_or_nil(execution_id),
        metadata: result_metadata(result, reporter_context),
        inserted_at: now,
        # Stamped by the database inside this INSERT (see statement_now/0), and
        # carried onto a conflicting row through EXCLUDED.updated_at.
        updated_at: statement_now()
      }
    end
  end

  # Composite checks select devices whose availability `updated_at` is later than
  # a mark they take with the database `now()` before reading, less a fixed
  # slack. That is only sound if `updated_at` is the database clock at the
  # writing statement: `now()` is the transaction start, and this upsert is one
  # autocommit statement, so a writer that began before a mark commits within
  # the slack. An application-side timestamp could be arbitrarily earlier than
  # the commit and fall behind the mark. Ecto evaluates a query value once per
  # row inside the INSERT.
  defp statement_now do
    from(n in fragment("SELECT (now() AT TIME ZONE 'utc') AS ts"), select: n.ts)
  end

  # Rows per availability upsert statement: each binds 13 values, and Postgres allows 65,535
  # per statement.
  @availability_upsert_rows 2_000

  defp bulk_upsert_agent_availability([]), do: []

  # Step 1 of update_device_availability/6's lock order: one sorted pass over the whole
  # ingest. A larger ingest is split into consecutive slices of the sorted rows, which
  # keeps the order.
  defp bulk_upsert_agent_availability(records) do
    on_conflict_query = availability_on_conflict_query()

    records
    |> dedupe_availability_records()
    |> Enum.chunk_every(@availability_upsert_rows)
    |> Enum.flat_map(&upsert_availability_rows(&1, on_conflict_query))
  end

  defp availability_on_conflict_query do
    # The chunks an agent sends for one execution, each its own ingest, are one observation
    # per device, as within an ingest (dedupe_availability_records/1): once any address
    # answered, the device is up for that execution, so a failure of another address in a
    # later chunk of the same execution never replaces it, and an answer
    # replaces a failure whatever their times. Across executions the newer result wins.
    from(a in DeviceAgentAvailability,
      where:
        fragment(
          """
          CASE
            WHEN EXCLUDED.execution_id IS NOT NULL AND EXCLUDED.execution_id = ?
              THEN EXCLUDED.is_available AND (NOT ? OR EXCLUDED.checked_at >= ?)
            ELSE EXCLUDED.checked_at >= ?
          END
          """,
          a.execution_id,
          a.is_available,
          a.checked_at,
          a.checked_at
        ),
      update: [
        set: [
          agent_name: fragment("EXCLUDED.agent_name"),
          is_available: fragment("EXCLUDED.is_available"),
          checked_at: fragment("EXCLUDED.checked_at"),
          response_time_ms: fragment("EXCLUDED.response_time_ms"),
          open_ports: fragment("EXCLUDED.open_ports"),
          sweep_modes_results: fragment("EXCLUDED.sweep_modes_results"),
          sweep_group_id: fragment("EXCLUDED.sweep_group_id"),
          execution_id: fragment("EXCLUDED.execution_id"),
          metadata: fragment("EXCLUDED.metadata"),
          updated_at: fragment("EXCLUDED.updated_at")
        ]
      ]
    )
  end

  defp upsert_availability_rows(records, on_conflict_query) do
    {count, accepted_observations} =
      Repo.insert_all(
        DeviceAgentAvailability,
        records,
        on_conflict: on_conflict_query,
        conflict_target: [:device_uid, :agent_id],
        returning: [:id, :device_uid, :is_available]
      )

    Logger.debug("SweepResultsIngestor: Upserted #{count} per-agent availability rows")

    accepted_observations
  rescue
    e ->
      raise_in_transaction!(e, __STACKTRACE__)
      Logger.error("SweepResultsIngestor: Failed to upsert per-agent availability: #{inspect(e)}")
      []
  end

  # One ingest can carry several results for the same (device_uid, agent_id): a
  # device swept at more than one address gets one result per address. They are one
  # observation of the device by that agent, and it is up when any address answered, as
  # the agent's own sweep aggregator decides. The answering address's result (its time,
  # response time and ports) is kept; with none, the freshest failure. The choice depends
  # only on the rows, never on their order in the batch, which decided it before: two
  # results with the same `checked_at` kept whichever came first. Postgres also rejects
  # ON CONFLICT DO UPDATE batches that touch the same row twice (cardinality_violation).
  #
  # Rows are returned in key order. Concurrent ingests from one agent share
  # keys, and inserting them in different orders deadlocks on the unique index;
  # map iteration order is not key order once an ingest exceeds 32 keys.
  @doc false
  def dedupe_availability_records(records) do
    records
    |> Enum.group_by(fn record -> {record.device_uid, record.agent_id} end)
    |> Enum.sort_by(fn {key, _rows} -> key end)
    |> Enum.map(fn {_key, rows} -> Enum.max_by(rows, &observation_rank/1) end)
  end

  # Answered first, then freshest, then the fastest response; a result without one last.
  defp observation_rank(record) do
    response =
      case Map.get(record, :response_time_ms) do
        ms when is_number(ms) -> {1, -ms}
        _ -> {0, 0}
      end

    {record.is_available == true, DateTime.to_unix(record.checked_at, :microsecond), response}
  end

  defp agent_display_name(agent_id) do
    Repo.one(from(a in Agent, where: a.uid == ^agent_id, select: coalesce(a.name, a.uid)))
  rescue
    _ -> nil
  end

  defp result_checked_at(result, fallback_timestamp) do
    result_observed_at(result) || to_usec_precision(fallback_timestamp)
  end

  defp result_observed_at(result) do
    with value when is_binary(value) <- result["last_sweep_time"] || result["lastSweepTime"],
         {:ok, parsed, _offset} <- DateTime.from_iso8601(value) do
      to_usec_precision(parsed)
    else
      _ -> nil
    end
  end

  defp utc_now_usec do
    to_usec_precision(DateTime.utc_now())
  end

  defp to_usec_precision(%DateTime{microsecond: {microsecond, _precision}} = datetime) do
    %{datetime | microsecond: {microsecond, 6}}
  end

  defp result_metadata(result, reporter_context) do
    %{}
    |> maybe_put_string("hostname", normalize_hostname(result["hostname"]))
    |> maybe_put_string("error", result["error"])
    |> Map.put("sweep_reporter_expectation", Atom.to_string(reporter_context.expectation))
    |> maybe_put_string("sweep_resolved_group_id", reporter_context.resolved_group_id)
    |> maybe_put_reported_agent_id(reporter_context)
  end

  defp maybe_put_reported_agent_id(metadata, %{
         authenticated_agent_id: authenticated_agent_id,
         reported_agent_id: reported_agent_id
       })
       when is_binary(authenticated_agent_id) and is_binary(reported_agent_id) and
              authenticated_agent_id != reported_agent_id do
    Map.put(metadata, "sweep_reported_agent_id", reported_agent_id)
  end

  defp maybe_put_reported_agent_id(metadata, _reporter_context), do: metadata

  defp maybe_put_string(map, _key, value) when value in [nil, ""], do: map
  defp maybe_put_string(map, key, value), do: Map.put(map, key, value)

  defp valid_uuid_or_nil(value) when is_binary(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> uuid
      :error -> nil
    end
  end

  defp valid_uuid_or_nil(_value), do: nil

  defp restore_deleted_devices([], _actor), do: :ok

  defp restore_deleted_devices(device_uids, actor) do
    case load_deleted_devices(device_uids, actor) do
      {:ok, devices} ->
        devices
        |> eligible_restore_uids()
        |> restore_eligible_devices(actor)

      {:error, reason} ->
        Logger.warning("SweepResultsIngestor: Restore lookup failed", error: inspect(reason))
        :ok
    end
  end

  @doc false
  def load_deleted_devices(device_uids, actor) do
    devices =
      Device
      |> Ash.Query.for_read(:read, %{include_deleted: true})
      |> Ash.Query.filter(uid in ^device_uids and not is_nil(deleted_at))
      |> Page.stream!(actor: actor)
      |> Enum.reduce([], fn device, acc -> [device | acc] end)

    {:ok, devices}
  rescue
    exception -> {:error, exception}
  end

  defp eligible_restore_uids(devices) do
    {merged, others} = Enum.split_with(devices, &merged_away?/1)
    {retained, others} = Enum.split_with(others, &Device.retained_tombstone?/1)
    record_restore_skips(merged, "merged-away", @merged_restore_skipped_event)
    record_restore_skips(retained, "retained", @retained_restore_skipped_event)

    others
    |> Enum.filter(&sweep_restorable?/1)
    |> Enum.map(& &1.uid)
  end

  # An answering sweep restores an expired device (EphemeralDeviceExpiry) whatever its
  # discovery sources (add-source-id-succession D12), because expiry judged it gone and the
  # answer disproves that. Every other tombstone has to meet restore_eligible?/1's rule.
  defp sweep_restorable?(device) do
    device.deleted_reason == "stale_ephemeral" or restore_eligible?(device)
  end

  # A device merged into another is never restored by a sweep (#4617). The address lookup
  # falls back to a tombstone when no live device holds the address, so a sweep that
  # finds a merged-away device's old address reaches its tombstone; restoring it would
  # bring back a duplicate of the survivor. The sweep saw an address, which is evidence,
  # not identity, so it is not credited to the survivor either. A retained tombstone
  # (`Device.retained_reasons/0`) is never restored by evidence at all. Each skip is
  # logged and counted rather than dropped silently.
  defp merged_away?(%{deleted_reason: "merged"}), do: true
  defp merged_away?(_device), do: false

  defp record_restore_skips([], _kind, _event), do: :ok

  defp record_restore_skips(devices, kind, event) do
    uids = Enum.map(devices, & &1.uid)

    Logger.info(
      "SweepResultsIngestor: not restoring #{length(uids)} #{kind} device(s) seen by a " <>
        "sweep: #{Enum.join(uids, ", ")}"
    )

    :telemetry.execute(event, %{count: length(uids)}, %{device_uids: uids})
  end

  defp restore_eligible_devices([], _actor), do: :ok

  defp restore_eligible_devices(eligible_uids, actor) do
    restore_query =
      Device
      |> Ash.Query.for_read(:read, %{include_deleted: true})
      |> Ash.Query.filter(uid in ^eligible_uids)

    case Ash.bulk_update(restore_query, :restore, %{},
           actor: actor,
           return_records?: false,
           return_errors?: true
         ) do
      %Ash.BulkResult{status: :success} ->
        :ok

      %Ash.BulkResult{status: :partial_success, errors: errors} ->
        Logger.warning("SweepResultsIngestor: Partial restore failures", errors: inspect(errors))

      %Ash.BulkResult{status: :error, errors: errors} ->
        Logger.warning("SweepResultsIngestor: Restore failed", errors: inspect(errors))
    end

    # A bulk update sends no notifications, and a restored device whose availability did not
    # change is not among the status rows hinted below.
    NotificationQueue.after_commit(fn -> DevicePubSub.broadcast_invalidated(eligible_uids) end)
  end

  defp restore_eligible?(device) do
    sources =
      device.discovery_sources
      |> List.wrap()
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&to_string/1)

    Enum.any?(sources, fn source -> String.downcase(source) != "sweep" and source != "" end)
  end

  defp observation_uids_for_status(observations, desired) do
    observations
    |> Enum.filter(&(&1.is_available == desired))
    |> Enum.map(& &1.device_uid)
    |> Enum.uniq()
  end

  defp availability_policy(reporter_context) do
    %{
      authenticated_agent_id: reporter_context.authenticated_agent_id,
      reporter_expectation: reporter_context.expectation
    }
  end

  defp expected_reporter?(%{authenticated_agent_id: agent_id, expectation: :expected})
       when is_binary(agent_id), do: true

  defp expected_reporter?(_reporter_context), do: false

  defp canonical_authorized_observation_uids([], _availability_policy), do: []

  defp canonical_authorized_observation_uids(_device_uids, %{reporter_expectation: :unknown}),
    do: []

  defp canonical_authorized_observation_uids(device_uids, availability_policy) do
    sql = """
    SELECT d.uid
    FROM ocsf_devices AS d
    WHERE d.uid = ANY($1)
      AND (
        (
          NULLIF(BTRIM(d.availability_source_agent_id), '') IS NOT NULL
          AND d.availability_source_agent_id = $2
          AND $3::text <> 'unknown'
        )
        OR (
          NULLIF(BTRIM(d.availability_source_agent_id), '') IS NULL
          AND $3::text = 'expected'
        )
      )
    """

    case Repo.query(sql, [
           device_uids,
           availability_policy.authenticated_agent_id,
           Atom.to_string(availability_policy.reporter_expectation)
         ]) do
      {:ok, %{rows: rows}} ->
        Enum.map(rows, fn [uid] -> uid end)

      {:error, reason} ->
        Logger.error(
          "SweepResultsIngestor: Failed to resolve canonical availability authority: #{inspect(reason)}"
        )

        []
    end
  end

  # Mark devices as available and reset consecutive failure count.
  #
  # The legacy value is true. It goes only to the compatibility table; the merged
  # resolver owns is_available (LegacyWrites). `was_available` is the legacy value before
  # this write, from the compatibility table.
  defp update_device_statuses_available([], _timestamp, _availability_policy), do: []

  defp update_device_statuses_available(device_uids, timestamp, availability_policy) do
    # DB connection's search_path determines the schema
    # Reset consecutive failure count to 0 when device becomes available
    sql = """
    UPDATE ocsf_devices AS d
    SET
      last_seen_time = $2::timestamptz,
      modified_time = $2::timestamptz,
      metadata = jsonb_set(
        jsonb_set(
          COALESCE(d.metadata, '{}'::jsonb),
          '{sweep_consecutive_failures}',
          '0'
        ),
        '{sweep_last_available_at}',
        to_jsonb($2::timestamptz)
      )
    FROM (
      -- Lock every row before writing any, in uid order (see query_status_update/2)
      SELECT locked.uid,
             CASE WHEN legacy.device_uid IS NULL
                  THEN locked.is_available ELSE legacy.is_available END AS was_available,
             locked.hostname, locked.ip
      FROM ocsf_devices AS locked
      LEFT JOIN device_availability_legacy AS legacy ON legacy.device_uid = locked.uid
      WHERE locked.uid = ANY($1)
      ORDER BY locked.uid
      FOR NO KEY UPDATE OF locked
    ) old
    WHERE d.uid = old.uid
      AND d.deleted_at IS NULL
      AND (
        (
          NULLIF(BTRIM(d.availability_source_agent_id), '') IS NOT NULL
          AND d.availability_source_agent_id = $3
          AND $4::text <> 'unknown'
        )
        OR (
          NULLIF(BTRIM(d.availability_source_agent_id), '') IS NULL
          AND $4::text = 'expected'
        )
      )
    RETURNING d.uid, old.was_available, true, old.hostname, old.ip
    """

    case availability_status_update(sql, [
           device_uids,
           timestamp,
           availability_policy.authenticated_agent_id,
           Atom.to_string(availability_policy.reporter_expectation)
         ]) do
      {:ok, rows} ->
        Logger.debug(
          "SweepResultsIngestor: Marked #{length(rows)} devices as available (reset failure count)"
        )

        rows

      {:error, reason} ->
        Logger.error("SweepResultsIngestor: Failed to mark devices available: #{inspect(reason)}")
        []
    end
  end

  # Default window for "available wins" when sweep interval cannot be determined
  @default_available_wins_window_seconds 60

  # Apply hysteresis for unavailable devices
  # Only marks device as unavailable after threshold consecutive failures
  # "Available wins" - skips devices recently marked available by another sweep
  defp update_device_statuses_with_hysteresis([], _timestamp, _group, _availability_policy),
    do: []

  defp update_device_statuses_with_hysteresis(device_uids, timestamp, group, availability_policy) do
    # DB connection's search_path determines the schema
    #
    # Hysteresis logic using metadata.sweep_consecutive_failures:
    # 1. Increment failure count
    # 2. Only set is_available=false if failure count >= threshold
    #
    # "Available wins" logic:
    # - Skip devices that are currently available from a recent successful sweep
    # - The window is based on the sweep interval (from sweep group config)
    # - This prevents multi-agent conflicts where one agent sees the device
    #   and another doesn't, causing availability flapping
    # - Do not use last_seen_time here: inventory integrations can refresh it
    #   independently and would otherwise keep failed sweep targets online forever.
    #
    # This prevents transient network issues from causing availability flapping.
    #
    # The computation runs against the legacy value (`old.was_available`) from the
    # compatibility table, which is also where the result goes (LegacyWrites).
    available_wins_window = get_available_wins_window(group)

    available_wins_cutoff = DateTime.shift(timestamp, second: -available_wins_window)

    sql = """
    UPDATE ocsf_devices AS d
    SET
      metadata = jsonb_set(
        COALESCE(d.metadata, '{}'::jsonb),
        '{sweep_consecutive_failures}',
        to_jsonb(COALESCE((d.metadata->>'sweep_consecutive_failures')::int, 0) + 1)
      ),
      modified_time = $3
    FROM (
      -- Lock every row before writing any, in uid order (see query_status_update/2)
      SELECT locked.uid,
             CASE WHEN legacy.device_uid IS NULL
                  THEN locked.is_available ELSE legacy.is_available END AS was_available,
             locked.hostname, locked.ip
      FROM ocsf_devices AS locked
      LEFT JOIN device_availability_legacy AS legacy ON legacy.device_uid = locked.uid
      WHERE locked.uid = ANY($1)
      ORDER BY locked.uid
      FOR NO KEY UPDATE OF locked
    ) old
    WHERE d.uid = old.uid
      AND d.deleted_at IS NULL
      -- "Available wins" - skip devices recently marked available by another sweep
      -- This prevents multi-agent flapping when one agent can reach device and another can't
      AND NOT (
        old.was_available = true
        AND COALESCE((d.metadata->>'sweep_last_available_at')::timestamptz > $4, false)
      )
      AND NOT EXISTS (
        SELECT 1
        FROM device_agent_availability daa
        WHERE daa.device_uid = d.uid
          AND daa.is_available = true
          AND daa.checked_at > $4
          AND (
            (
              NULLIF(BTRIM(d.availability_source_agent_id), '') IS NOT NULL
              AND daa.agent_id = d.availability_source_agent_id
              AND COALESCE(daa.metadata->>'sweep_reporter_expectation', 'legacy') <> 'unknown'
            )
            OR (
              NULLIF(BTRIM(d.availability_source_agent_id), '') IS NULL
              AND COALESCE(daa.metadata->>'sweep_reporter_expectation', 'legacy')
                NOT IN ('unexpected', 'unknown')
            )
          )
      )
      AND (
        (
          NULLIF(BTRIM(d.availability_source_agent_id), '') IS NOT NULL
          AND d.availability_source_agent_id = $5
          AND $6::text <> 'unknown'
        )
        OR (
          NULLIF(BTRIM(d.availability_source_agent_id), '') IS NULL
          AND $6::text = 'expected'
        )
      )
    RETURNING d.uid, old.was_available,
      CASE
        WHEN COALESCE((d.metadata->>'sweep_consecutive_failures')::int, 0) >= $2 THEN false
        ELSE old.was_available
      END,
      old.hostname, old.ip
    """

    case availability_status_update(sql, [
           device_uids,
           @unavailable_threshold,
           timestamp,
           available_wins_cutoff,
           availability_policy.authenticated_agent_id,
           Atom.to_string(availability_policy.reporter_expectation)
         ]) do
      {:ok, rows} ->
        count = length(rows)
        skipped = length(device_uids) - count

        if skipped > 0 do
          Logger.info(
            "SweepResultsIngestor: Applied hysteresis to #{count} devices, " <>
              "skipped #{skipped} recently-available devices (available wins, window: #{available_wins_window}s)"
          )
        else
          Logger.debug(
            "SweepResultsIngestor: Applied hysteresis to #{count} devices (threshold: #{@unavailable_threshold})"
          )
        end

        rows

      {:error, reason} ->
        Logger.error("SweepResultsIngestor: Failed to apply hysteresis: #{inspect(reason)}")
        []
    end
  end

  # Get the "available wins" window based on the sweep group's configured interval
  defp get_available_wins_window(%SweepGroup{interval: interval}) when is_binary(interval),
    do: SweepMonitorWorker.parse_interval_to_seconds(interval)

  defp get_available_wins_window(_group), do: @default_available_wins_window_seconds

  defp maybe_add_sweep_source(device_uids) do
    add_sweep_to_discovery_sources(device_uids)
  end

  # When a device responds as available to an expected reporter on an address in a
  # strictly stronger fitness class than its stored primary (for example, a usable
  # IPv4 over a stored fe80:: link-local or nil), promote that live swept address
  # as primary. Same-class addresses (e.g. private vs public IPv4 on a multi-homed
  # host) are never swapped.
  defp promote_swept_primary_ips(_batches, [], _reporter_context, _seen_at, _modified_at), do: []

  defp promote_swept_primary_ips(batches, available_uids, reporter_context, seen_at, modified_at) do
    if expected_reporter?(reporter_context) do
      do_promote_swept_primary_ips(batches, available_uids, seen_at, modified_at)
    else
      []
    end
  end

  defp do_promote_swept_primary_ips(batches, available_uids, seen_at, modified_at) do
    candidates = best_available_ips_by_uid(batches, MapSet.new(available_uids))

    if map_size(candidates) == 0 do
      []
    else
      {uids, ips} =
        candidates
        |> Enum.sort_by(&elem(&1, 0))
        |> Enum.unzip()

      sql = """
      WITH candidates AS (
        SELECT uid, ip
        FROM unnest($1::text[], $2::text[]) AS t(uid, ip)
      ),
      locked AS (
        SELECT d.uid, d.partition, c.ip
        FROM ocsf_devices AS d
        JOIN candidates AS c ON c.uid = d.uid
        WHERE d.deleted_at IS NULL
          AND platform.sr_address_strength(c.ip) / 100 > COALESCE(platform.sr_address_strength(d.ip), 0) / 100
        ORDER BY d.uid
        FOR NO KEY UPDATE OF d
      )
      UPDATE ocsf_devices AS d
      SET
        ip = locked.ip,
        ip_source = 'sweep',
        ip_seen_at = ($3::timestamptz AT TIME ZONE 'utc'),
        modified_time = ($4::timestamptz AT TIME ZONE 'utc')
      FROM locked
      WHERE d.uid = locked.uid
        AND d.deleted_at IS NULL
        AND platform.sr_address_strength(locked.ip) / 100 > COALESCE(platform.sr_address_strength(d.ip), 0) / 100
        AND NOT EXISTS (
          SELECT 1
          FROM ocsf_devices AS owner
          WHERE owner.deleted_at IS NULL
            AND owner.uid <> d.uid
            AND owner.partition = locked.partition
            AND owner.ip = locked.ip
        )
      RETURNING d.uid
      """

      opts = if Repo.in_transaction?(), do: [mode: :savepoint], else: []

      case Repo.query(sql, [uids, ips, seen_at, modified_at], opts) do
        {:ok, %{rows: rows}} ->
          Enum.map(rows, &hd/1)

        {:error, %Postgrex.Error{postgres: %{code: :unique_violation}}} ->
          Logger.debug(
            "SweepResultsIngestor: skipped primary IP promotion due to concurrent active IP owner"
          )

          []

        {:error, reason} ->
          Logger.warning(
            "SweepResultsIngestor: failed to promote swept primary IPs: #{inspect(reason)}"
          )

          []
      end
    end
  end

  defp best_available_ips_by_uid(batches, available_uid_set) do
    by_uid =
      Enum.reduce(batches, %{}, fn {results, device_map}, acc ->
        Enum.reduce(results, acc, fn result, inner ->
          ip = extract_ip(result)
          uid = device_id_for_ip(device_map, ip)

          if result_available?(result) and is_binary(uid) and
               MapSet.member?(available_uid_set, uid) and Address.strength(ip) > 0 do
            Map.update(inner, uid, ip, fn current ->
              if Address.better?(ip, current), do: ip, else: current
            end)
          else
            inner
          end
        end)
      end)

    # Drop any address claimed by more than one device in the same batch so the
    # multi-row update cannot collide on ocsf_devices_unique_active_ip_idx.
    ip_counts = Enum.frequencies(Map.values(by_uid))
    Map.filter(by_uid, fn {_uid, ip} -> Map.get(ip_counts, ip) == 1 end)
  end

  defp add_sweep_to_discovery_sources(device_uids) do
    # DB connection's search_path determines the schema
    # Use unqualified table name since search_path is set by CNPG credentials
    sql = """
    UPDATE ocsf_devices AS d
    SET discovery_sources = array_append(
      COALESCE(d.discovery_sources, ARRAY[]::text[]),
      'sweep'
    )
    FROM (
      -- Lock every row before writing any, in uid order (see query_status_update/2)
      SELECT uid
      FROM ocsf_devices
      WHERE uid = ANY($1)
        AND deleted_at IS NULL
        AND NOT ('sweep' = ANY(COALESCE(discovery_sources, ARRAY[]::text[])))
      ORDER BY uid
      FOR NO KEY UPDATE
    ) locked
    WHERE d.uid = locked.uid
      AND d.deleted_at IS NULL
      AND NOT ('sweep' = ANY(COALESCE(d.discovery_sources, ARRAY[]::text[])))
    """

    _ = query_status_update(sql, [device_uids])
    :ok
  end

  # Concurrent sweep batches (one per sweep group and reporting agent) and the sync
  # ingestor write overlapping `ocsf_devices` rows at the same time. A multi-row UPDATE
  # locks rows in whatever order its plan visits them, so two writers that each hold a
  # row the other needs deadlock. Each statement here therefore locks its rows in uid
  # order, the order the identity fence and DeviceWrites lock in, before writing any.
  #
  # A sync that locks more rows during address release can still deadlock with
  # the sweep. A deadlock aborts the transaction, so fenced_device_availability_write/4
  # retries the whole fenced write only when it owns the transaction. Otherwise
  # the error propagates to the edge-record ledger for redelivery.

  # Keep the legacy update and compatibility write in the same transaction.
  # Each returned row is
  # [uid, previous legacy value, new legacy value, hostname, ip].
  defp availability_status_update(sql, params, attempt \\ 1) do
    in_transaction? = Repo.in_transaction?()

    result =
      Repo.transaction(fn ->
        case Repo.query(sql, params) do
          {:ok, %{rows: rows}} ->
            LegacyWrites.record(Enum.map(rows, fn [uid, _was, now | _] -> {uid, now} end))
            rows

          {:error, error} ->
            Repo.rollback(error)
        end
      end)

    case result do
      {:ok, rows} ->
        {:ok, rows}

      {:error, error} when is_exception(error) and in_transaction? ->
        raise error

      {:error, %Postgrex.Error{postgres: %{code: :deadlock_detected}} = error}
      when attempt < @status_update_attempts ->
        Logger.info(
          "SweepResultsIngestor: device availability update deadlocked; retrying " <>
            "(attempt #{attempt + 1} of #{@status_update_attempts}): #{inspect(error)}"
        )

        availability_status_update(sql, params, attempt + 1)

      {:error, _reason} = error ->
        error
    end
  end

  defp query_status_update(sql, params, attempt \\ 1) do
    in_transaction? = Repo.in_transaction?()

    case Repo.query(sql, params) do
      {:error, error} when is_exception(error) and in_transaction? ->
        raise error

      {:error, %Postgrex.Error{postgres: %{code: :deadlock_detected}} = error}
      when attempt < @status_update_attempts ->
        Logger.info(
          "SweepResultsIngestor: device status update deadlocked; retrying " <>
            "(attempt #{attempt + 1} of #{@status_update_attempts}): #{inspect(error)}"
        )

        query_status_update(sql, params, attempt + 1)

      result ->
        result
    end
  end

  defp update_execution(execution_id, sweep_group_id, stats, scanner_metrics, actor, opts) do
    expected_total_hosts = Keyword.get(opts, :expected_total_hosts)
    is_final = Keyword.get(opts, :is_final, true)
    is_cancelled = Keyword.get(opts, :is_cancelled, false)
    banner_grab_summary = Keyword.get(opts, :banner_grab_summary)
    request_id = Keyword.get(opts, :request_id)
    reporter_context = Keyword.fetch!(opts, :reporter_context)

    updated_at = DateTime.truncate(DateTime.utc_now(), :microsecond)
    inc_fields = execution_inc_fields(stats, expected_total_hosts)
    set_fields = execution_set_fields(updated_at, scanner_metrics)

    decision = %{
      chunk_index: Keyword.get(opts, :chunk_index),
      total_chunks: Keyword.get(opts, :total_chunks),
      is_final: is_final,
      is_cancelled: is_cancelled,
      cancel_marker: Keyword.get(opts, :cancel_marker, false),
      marker_chunk_indexes: Keyword.get(opts, :marker_chunk_indexes)
    }

    # A closed execution (failed, reaped, or superseded) keeps its final state.
    # A chunk the agent sent before it stopped has already recorded its host
    # observations, but must not bump the run's progress or complete it.
    # The cancel marker carries no data chunk. It latches cancellation and
    # names the exact data chunks the agent appended. A cancelled record moves
    # a completed execution to cancelled without counting hosts again. A
    # running execution closes only when every expected data chunk is in and a
    # final data chunk or the marker has been seen. Returning nil skips the
    # progress broadcast, which would put a closed run back on the
    # running-scans panel.
    case update_running_execution_row(execution_id, inc_fields, set_fields, decision) do
      {0, _terminal} ->
        Logger.info(
          "SweepResultsIngestor: Execution #{execution_id} is not running; " <>
            "leaving its progress and status unchanged"
        )

        {nil, nil}

      {_updated, terminal} ->
        maybe_set_expected_total(execution_id, expected_total_hosts, updated_at)

        if terminal in [:completed, :cancelled] do
          record_group_execution(reporter_context, actor)
        end

        maybe_record_banner_grab_phase(
          execution_id,
          sweep_group_id,
          banner_grab_summary,
          request_id,
          actor,
          is_final
        )

        {fetch_execution(execution_id), terminal}
    end
  end

  defp maybe_record_banner_grab_phase(
         _execution_id,
         _sweep_group_id,
         _summary,
         _request_id,
         _actor,
         false
       ), do: :ok

  defp maybe_record_banner_grab_phase(
         _execution_id,
         _sweep_group_id,
         nil,
         _request_id,
         _actor,
         true
       ), do: :ok

  defp maybe_record_banner_grab_phase(
         _execution_id,
         _sweep_group_id,
         summary,
         _request_id,
         _actor,
         true
       )
       when summary == %{}, do: :ok

  defp maybe_record_banner_grab_phase(
         execution_id,
         sweep_group_id,
         summary,
         request_id,
         actor,
         true
       ) do
    audited_summary = banner_grab_audit_summary(summary)
    audit_context = audit_context(sweep_group_id, request_id)
    audit_actor = audit_actor(actor, request_id)

    case Ash.get(SweepGroupExecution, execution_id, actor: audit_actor) do
      {:ok, execution} ->
        execution
        |> Ash.Changeset.for_update(
          :record_banner_grab_phase,
          %{banner_grab_summary: audited_summary},
          actor: audit_actor
        )
        |> Ash.Changeset.set_context(audit_context)
        |> Ash.update(actor: audit_actor)
        |> case do
          {:ok, _updated} ->
            :ok

          {:error, reason} ->
            record_banner_grab_audit_failure(
              :update_failed,
              execution_id,
              sweep_group_id,
              reason
            )

            :ok
        end

      {:error, reason} ->
        record_banner_grab_audit_failure(
          :load_failed,
          execution_id,
          sweep_group_id,
          reason
        )

        :ok
    end
  end

  defp audit_context(sweep_group_id, request_id) do
    %{}
    |> maybe_put_context(:sweep_group_id, sweep_group_id)
    |> maybe_put_context(:request_id, request_id)
  end

  defp maybe_put_context(context, _key, nil), do: context
  defp maybe_put_context(context, _key, ""), do: context
  defp maybe_put_context(context, key, value), do: Map.put(context, key, value)

  defp audit_actor(%{} = actor, request_id) when is_binary(request_id) and request_id != "",
    do: Map.put(actor, :request_id, request_id)

  defp audit_actor(actor, _request_id), do: actor

  @doc false
  def banner_grab_audit_summary(summary) when is_map(summary) do
    %{
      "probe_count" => counter(summary, "sweep_banner_grab_probes_total"),
      "banner_match_count" => counter(summary, "sweep_banner_grab_matches_total"),
      "empty_response_count" => counter(summary, "sweep_banner_grab_empty_response_total"),
      "error_count" => banner_grab_error_count(summary),
      "total_bytes_received" => counter(summary, "sweep_banner_grab_bytes_received_total"),
      "counters" => sanitize_banner_grab_counters(summary)
    }
  end

  # Filter the agent-supplied summary down to allowlisted keys, validating each
  # value against its expected type. Mismatched values are dropped (not coerced)
  # so that the persisted audit row never contains attacker-controlled blobs,
  # and a telemetry event is emitted per dropped key for observability.
  defp sanitize_banner_grab_counters(summary) do
    Enum.reduce(@banner_grab_counter_keys, %{}, fn {key, type}, acc ->
      case Map.fetch(summary, key) do
        :error ->
          acc

        {:ok, value} ->
          if valid_counter_value?(value, type) do
            Map.put(acc, key, value)
          else
            emit_counter_dropped(key, type, value)
            acc
          end
      end
    end)
  end

  defp valid_counter_value?(value, :non_neg_integer) when is_integer(value) and value >= 0,
    do: true

  defp valid_counter_value?(_value, _type), do: false

  defp emit_counter_dropped(key, expected_type, value) do
    :telemetry.execute(
      @banner_grab_counter_dropped_event,
      %{count: 1, banner_grab_counter_dropped_total: 1},
      %{
        counter_key: key,
        expected_type: expected_type,
        value_type: counter_value_type(value)
      }
    )
  end

  defp counter_value_type(value) when is_integer(value), do: :integer
  defp counter_value_type(value) when is_float(value), do: :float
  defp counter_value_type(value) when is_binary(value), do: :binary
  defp counter_value_type(value) when is_map(value), do: :map
  defp counter_value_type(value) when is_list(value), do: :list
  defp counter_value_type(value) when is_atom(value), do: :atom
  defp counter_value_type(_value), do: :other

  @doc false
  def record_banner_grab_audit_failure(operation, execution_id, sweep_group_id, reason) do
    reason_text = inspect(reason)

    Logger.error("SweepResultsIngestor: failed to record banner-grab audit summary",
      operation: operation,
      execution_id: execution_id,
      sweep_group_id: sweep_group_id,
      reason: reason_text
    )

    :telemetry.execute(
      @banner_grab_audit_failed_event,
      %{count: 1, banner_grab_audit_failed_total: 1},
      %{
        operation: operation,
        execution_id: to_string(execution_id),
        sweep_group_id: to_string(sweep_group_id),
        reason: reason_text
      }
    )
  end

  defp banner_grab_error_count(summary) do
    counter(summary, "sweep_banner_grab_errors_total") +
      counter(summary, "sweep_banner_grab_connection_reset_total") +
      counter(summary, "sweep_banner_grab_timeout_total")
  end

  defp counter(summary, key) do
    case Map.get(summary, key) do
      value when is_integer(value) and value >= 0 -> value
      value when is_float(value) and value >= 0 -> trunc(value)
      value when is_binary(value) -> parse_counter(value)
      _ -> 0
    end
  end

  defp parse_counter(value) do
    case Integer.parse(value) do
      {parsed, ""} when parsed >= 0 -> parsed
      _ -> 0
    end
  end

  defp execution_inc_fields(stats, nil) do
    [
      hosts_available: stats.hosts_available,
      hosts_failed: stats.hosts_failed,
      hosts_total: stats.hosts_total
    ]
  end

  defp execution_inc_fields(stats, _expected_total_hosts) do
    [
      hosts_available: stats.hosts_available,
      hosts_failed: stats.hosts_failed
    ]
  end

  defp execution_set_fields(updated_at, scanner_metrics) do
    set_fields = [updated_at: updated_at]

    if scanner_metrics do
      Keyword.put(set_fields, :scanner_metrics, scanner_metrics)
    else
      set_fields
    end
  end

  # A cancelled chunk may move an execution that already completed.
  # A running execution stays running until every chunk has arrived.
  # :failed stays closed.
  defp update_running_execution_row(execution_id, inc_fields, set_fields, decision) do
    statuses = if decision.is_cancelled, do: [:running, :completed], else: [:running]

    {:ok, written} =
      Repo.transaction(fn ->
        execution =
          Repo.one(
            from(e in SweepGroupExecution,
              where: e.id == ^execution_id and e.status in ^statuses,
              lock: "FOR UPDATE"
            )
          )

        cond do
          is_nil(execution) ->
            {0, nil}

          execution.status == :completed ->
            cancel_completed_execution(execution_id, set_fields)

          true ->
            write_running_execution(execution, inc_fields, set_fields, decision)
        end
      end)

    written
  end

  defp cancel_completed_execution(execution_id, set_fields) do
    {count, _} =
      Repo.update_all(
        from(e in SweepGroupExecution, where: e.id == ^execution_id and e.status == :completed),
        set: [
          status: :cancelled,
          close_cancelled: true,
          updated_at: Keyword.fetch!(set_fields, :updated_at)
        ]
      )

    {count, :reclassified}
  end

  defp write_running_execution(execution, inc_fields, set_fields, decision) do
    received = remember_data_chunk(execution.received_chunk_indexes, decision)
    cancelled = decision.is_cancelled or execution.close_cancelled

    terminal_seen =
      execution.close_terminal_seen or decision.cancel_marker or decision.is_final

    {chunk_count, expected_indexes} = expected_chunks(execution, decision)
    expected = expected_set(chunk_count, expected_indexes)
    terminal = execution_terminal(received, expected, terminal_seen, cancelled)

    set_fields =
      Keyword.merge(set_fields,
        received_chunk_indexes: received,
        expected_chunk_count: chunk_count,
        expected_chunk_indexes: expected_indexes,
        close_cancelled: cancelled,
        close_terminal_seen: terminal_seen
      )

    set_fields =
      if terminal in [:completed, :cancelled] do
        completed_at = DateTime.truncate(DateTime.utc_now(), :second)

        set_fields
        |> Keyword.put(:status, terminal)
        |> Keyword.put(:completed_at, completed_at)
        |> Keyword.put(:duration_ms, execution_duration(execution.started_at, completed_at))
      else
        set_fields
      end

    {count, _} =
      Repo.update_all(
        from(e in SweepGroupExecution, where: e.id == ^execution.id and e.status == :running),
        inc: inc_fields,
        set: set_fields
      )

    {count, terminal}
  end

  defp remember_data_chunk(indexes, %{cancel_marker: true}), do: data_indexes(indexes)

  defp remember_data_chunk(indexes, %{chunk_index: chunk_index})
       when is_integer(chunk_index) and chunk_index >= 0 do
    data_indexes([chunk_index | List.wrap(indexes)])
  end

  defp remember_data_chunk(indexes, _decision), do: data_indexes(indexes)

  defp data_indexes(indexes) do
    indexes
    |> List.wrap()
    |> Enum.filter(&(is_integer(&1) and &1 >= 0))
    |> Enum.uniq()
    |> Enum.sort()
  end

  # A cancel marker's index set is exact and overrides the count the data
  # chunks carry. Otherwise the first positive chunk count is kept.
  defp expected_chunks(_execution, %{cancel_marker: true, marker_chunk_indexes: indexes}) do
    indexes = data_indexes(indexes)
    {length(indexes), indexes}
  end

  defp expected_chunks(%{expected_chunk_indexes: indexes} = execution, _decision)
       when is_list(indexes),
       do: {execution.expected_chunk_count, indexes}

  defp expected_chunks(%{expected_chunk_count: count}, _decision)
       when is_integer(count) and count > 0, do: {count, nil}

  defp expected_chunks(_execution, %{total_chunks: total}) when is_integer(total) and total > 0,
    do: {total, nil}

  defp expected_chunks(execution, _decision), do: {execution.expected_chunk_count, nil}

  defp expected_set(_count, indexes) when is_list(indexes), do: indexes

  defp expected_set(count, nil) when is_integer(count) and count > 0,
    do: Enum.to_list(0..(count - 1))

  defp expected_set(_count, nil), do: nil

  defp execution_terminal(received, expected, terminal_seen, cancelled) do
    closes? = terminal_seen and (is_nil(expected) or received == expected)

    cond do
      not closes? -> :running
      cancelled -> :cancelled
      true -> :completed
    end
  end

  defp execution_duration(%DateTime{} = started_at, %DateTime{} = completed_at) do
    DateTime.diff(completed_at, started_at, :millisecond)
  end

  defp execution_duration(_started_at, _completed_at), do: nil

  defp maybe_set_expected_total(_execution_id, nil, _updated_at), do: :ok

  defp maybe_set_expected_total(execution_id, expected_total_hosts, updated_at) do
    Repo.update_all(
      from(e in SweepGroupExecution,
        where:
          e.id == ^execution_id and
            (is_nil(e.hosts_total) or e.hosts_total < ^expected_total_hosts),
        update: [set: [hosts_total: ^expected_total_hosts, updated_at: ^updated_at]]
      ),
      []
    )

    :ok
  end

  defp fetch_execution(execution_id) do
    Repo.one(
      from(e in SweepGroupExecution,
        where: e.id == ^execution_id,
        select: %{
          id: e.id,
          sweep_group_id: e.sweep_group_id,
          agent_id: e.agent_id,
          status: e.status,
          started_at: e.started_at,
          completed_at: e.completed_at,
          duration_ms: e.duration_ms,
          hosts_total: e.hosts_total,
          hosts_available: e.hosts_available,
          hosts_failed: e.hosts_failed,
          banner_grab_summary: e.banner_grab_summary
        }
      )
    )
  end

  defp ensure_execution_exists(
         execution_id,
         reporter_context,
         config_version,
         expected_total_hosts,
         repo
       ) do
    cond do
      match?({:error, _reason}, reporter_context.execution_result) ->
        reporter_context.execution_result

      match?({:error, _reason}, reporter_context.group_result) ->
        reporter_context.group_result

      not is_nil(reporter_context.execution) ->
        with :ok <- validate_execution_owner(reporter_context.execution, reporter_context) do
          Logger.debug("SweepResultsIngestor: Execution #{execution_id} already exists")
          :ok
        end

      is_nil(reporter_context.resolved_group_id) ->
        Logger.warning(
          "SweepResultsIngestor: Cannot create execution - no sweep_group_id provided"
        )

        {:error, :missing_sweep_group_id}

      is_nil(reporter_context.group) ->
        {:error, :unresolved_sweep_group}

      is_nil(reporter_context.authenticated_agent_id) ->
        {:error, :conflicting_execution_reporter}

      true ->
        create_execution(
          execution_id,
          reporter_context,
          config_version,
          expected_total_hosts,
          repo
        )
    end
  end

  defp create_execution(
         execution_id,
         reporter_context,
         config_version,
         expected_total_hosts,
         repo
       ) do
    now = DateTime.utc_now()
    started_at = DateTime.truncate(now, :second)
    inserted_at = DateTime.truncate(now, :microsecond)
    hosts_total = expected_total_hosts || 0
    sweep_group_id = reporter_context.resolved_group_id
    agent_id = reporter_context.authenticated_agent_id

    # DB connection's search_path determines the schema
    record = %{
      id: execution_id,
      sweep_group_id: sweep_group_id,
      agent_id: agent_id,
      config_version: config_version,
      status: :running,
      started_at: started_at,
      hosts_total: hosts_total,
      hosts_available: 0,
      hosts_failed: 0,
      inserted_at: inserted_at,
      updated_at: inserted_at
    }

    {inserted_count, _} =
      repo.insert_all(
        SweepGroupExecution,
        [record],
        on_conflict: :nothing,
        returning: false
      )

    with {:ok, winning_execution} <- load_execution_identity(execution_id, repo),
         :ok <-
           validate_inserted_or_winning_execution_owner(
             inserted_count,
             winning_execution,
             reporter_context
           ) do
      case inserted_count do
        1 ->
          Logger.info(
            "SweepResultsIngestor: Created execution record #{execution_id} for group #{sweep_group_id}"
          )

          # Broadcast new execution for real-time UI updates
          execution = %{
            id: execution_id,
            sweep_group_id: sweep_group_id,
            agent_id: agent_id,
            started_at: started_at,
            config_version: config_version
          }

          NotificationQueue.after_commit(fn -> SweepPubSub.broadcast_started(execution) end)

          {:created, started_at, :inserted}

        0 ->
          Logger.debug("SweepResultsIngestor: Execution #{execution_id} already exists (race)")
          {:created, started_at, :existing}
      end
    end
  rescue
    e ->
      Logger.error("SweepResultsIngestor: Failed to create execution: #{inspect(e)}")
      {:error, e}
  end

  defp record_group_execution(%{expectation: :expected, group: %SweepGroup{} = group}, actor) do
    group
    |> Ash.Changeset.for_update(:record_execution, %{}, actor: actor)
    |> Ash.update(actor: actor, return_notifications?: true)
    |> case do
      {:ok, _updated, notifications} ->
        NotificationQueue.notify_after_commit(notifications)

      {:error, reason} ->
        Logger.warning(
          "SweepResultsIngestor: failed to record last_run_at for group #{group.id}: #{inspect(reason)}"
        )

        :ok
    end
  end

  defp record_group_execution(_reporter_context, _actor), do: :ok

  defp validate_execution_owner(nil, _reporter_context),
    do: {:error, :unresolved_execution_identity}

  defp validate_execution_owner(execution, reporter_context) do
    authenticated_agent_id = valid_reporter_uid(reporter_context.authenticated_agent_id)

    cond do
      execution.sweep_group_id != reporter_context.resolved_group_id ->
        {:error, :conflicting_execution_group}

      is_nil(authenticated_agent_id) ->
        {:error, :conflicting_execution_reporter}

      valid_reporter_uid(execution.agent_id) != authenticated_agent_id ->
        {:error, :conflicting_execution_reporter}

      true ->
        :ok
    end
  end

  defp validate_inserted_or_winning_execution_owner(0, winning_execution, reporter_context) do
    validate_execution_owner(winning_execution, reporter_context)
  end

  defp validate_inserted_or_winning_execution_owner(1, nil, _reporter_context),
    do: {:error, :unresolved_execution_identity}

  defp validate_inserted_or_winning_execution_owner(1, inserted_execution, reporter_context) do
    validate_execution_owner(inserted_execution, reporter_context)
  end

  defp maybe_mark_superseded_executions(
         %{authenticated_agent_id: agent_id, expectation: expectation} = reporter_context,
         execution_id,
         now
       )
       when is_binary(agent_id) and expectation in [:expected, :unexpected] do
    mark_superseded_executions(
      reporter_context.resolved_group_id,
      agent_id,
      execution_id,
      now
    )
  end

  defp maybe_mark_superseded_executions(_reporter_context, _execution_id, _now), do: :ok

  defp mark_superseded_executions(nil, _agent_id, _execution_id, _now), do: :ok
  defp mark_superseded_executions("", _agent_id, _execution_id, _now), do: :ok

  defp mark_superseded_executions(sweep_group_id, agent_id, execution_id, now) do
    base_query =
      from(e in SweepGroupExecution,
        where:
          e.sweep_group_id == ^sweep_group_id and e.status == :running and
            e.id != ^execution_id,
        select: e.id,
        order_by: [asc: e.id],
        lock: "FOR UPDATE SKIP LOCKED"
      )

    query =
      if is_binary(agent_id) and agent_id != "" do
        from(e in base_query, where: e.agent_id == ^agent_id)
      else
        base_query
      end

    # Two concurrent new-execution inserts each hold a speculative lock on their
    # own row and try to supersede the other. A plain UPDATE blocks on the other
    # transaction's speculative lock, creating a circular ShareLock wait.
    # SELECT … FOR UPDATE SKIP LOCKED acquires row locks in ascending id order
    # and skips any row that is currently speculatively locked, breaking the
    # cycle. The surrounding Repo.transaction ensures the SELECT and UPDATE share
    # the same connection; when nested inside an outer transaction Ecto 3.x
    # reuses that connection directly (no savepoint is created).
    Repo.transaction(fn ->
      ids = Repo.all(query)

      if ids != [] do
        Repo.update_all(
          from(e in SweepGroupExecution, where: e.id in ^ids),
          set: [
            status: :failed,
            completed_at: now,
            updated_at: DateTime.truncate(DateTime.utc_now(), :microsecond),
            error_message: "superseded by new execution"
          ]
        )
      end
    end)

    :ok
  end

  defp merge_stats(stats1, stats2) do
    %{
      hosts_total: Map.get(stats1, :hosts_total, 0) + Map.get(stats2, :hosts_total, 0),
      hosts_available:
        Map.get(stats1, :hosts_available, 0) + Map.get(stats2, :hosts_available, 0),
      hosts_failed: Map.get(stats1, :hosts_failed, 0) + Map.get(stats2, :hosts_failed, 0),
      devices_updated: stats1.devices_updated + Map.get(stats2, :devices_updated, 0),
      devices_created: stats1.devices_created + Map.get(stats2, :devices_created, 0),
      seed_uid_collisions:
        Map.get(stats1, :seed_uid_collisions, 0) + Map.get(stats2, :seed_uid_collisions, 0),
      mapper_dispatched:
        Map.get(stats1, :mapper_dispatched, 0) + Map.get(stats2, :mapper_dispatched, 0),
      mapper_suppressed:
        Map.get(stats1, :mapper_suppressed, 0) + Map.get(stats2, :mapper_suppressed, 0),
      mapper_skipped: Map.get(stats1, :mapper_skipped, 0) + Map.get(stats2, :mapper_skipped, 0),
      mapper_failed: Map.get(stats1, :mapper_failed, 0) + Map.get(stats2, :mapper_failed, 0),
      aliases_confirmed:
        Map.get(stats1, :aliases_confirmed, 0) + Map.get(stats2, :aliases_confirmed, 0)
    }
  end

  defp broadcast_execution_progress(
         execution_id,
         execution,
         terminal,
         stats,
         chunk_index,
         total_chunks
       ) do
    if is_nil(execution) do
      :ok
    else
      hosts_available = execution.hosts_available || 0
      hosts_failed = execution.hosts_failed || 0
      hosts_processed = hosts_available + hosts_failed

      progress = %{
        sweep_group_id: Map.get(execution, :sweep_group_id),
        agent_id: Map.get(execution, :agent_id),
        started_at: Map.get(execution, :started_at),
        batch_num: (chunk_index || 0) + 1,
        total_batches: total_chunks || 1,
        hosts_processed: hosts_processed,
        hosts_available: hosts_available,
        hosts_failed: hosts_failed,
        hosts_total: Map.get(execution, :hosts_total) || 0,
        devices_created: stats.devices_created,
        devices_updated: stats.devices_updated
      }

      NotificationQueue.after_commit(fn ->
        SweepPubSub.broadcast_progress(execution_id, progress)

        if terminal in [:completed, :cancelled, :reclassified] do
          SweepPubSub.broadcast_completed(execution, %{
            hosts_total: execution.hosts_total,
            hosts_available: hosts_available,
            hosts_failed: hosts_failed,
            devices_created: stats.devices_created,
            devices_updated: stats.devices_updated
          })
        end
      end)
    end
  end
end
