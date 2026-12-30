defmodule ServiceRadar.EventWriter.DeviceCorrelation do
  @moduledoc """
  Resolves scanner/event identities to canonical inventory device UIDs.

  Event producers often know a hostname, node name, agent id, or IP address before
  they know the canonical `ocsf_devices.uid`. This helper keeps OCSF event
  metadata stable by preferring explicit device UIDs, then agent and workload
  mappings, then inventory IP lookups, and finally hostname/name lookups as a
  unique last resort. Name lookups are scoped to the candidate's partition when
  present and attribute only when exactly one live device matches; an ambiguous
  name leaves the event unattributed without falling through, emits
  `[:serviceradar, :event_writer, :device_correlation, :cache]` with
  `%{result: :ambiguous_name}`, and is negatively cached as a miss.

  On a cache miss, agent and workload mappings to an `sr:` UID must resolve to a
  live device. A merged UID can redirect to the survivor. A non-merge deletion
  makes that mapping unusable, so resolution continues with the next input.

  Outside an active `ServiceRadar.Repo` transaction, each database lookup runs
  in a linked task with a 1,500 ms budget. Inside an active transaction
  (`Repo.in_transaction?()`), the lookup runs inline on the caller's existing
  transaction connection so it never checks out a nested pool connection or
  self-deadlocks on the Ecto sandbox connection. In either mode, a lookup
  timeout or database connection failure stops remaining database fallbacks for
  that candidate and returns `nil` without caching the result, so a later event
  can retry. It increments the `:other_results` lane's `:timeout` counter and
  emits `[:serviceradar, :event_writer, :device_correlation, :lookup_timeout]`
  with caller, operation, and reason metadata, plus one caller-naming warning.
  """

  import Ash.Expr

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.EventWriter.DeviceCorrelationCache
  alias ServiceRadar.Identity.DeviceLookup
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Ingestion.RuntimeMetrics
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.Identity.Resolver
  alias ServiceRadar.Repo

  require Ash.Query
  require Logger

  @lookup_timeout_ms 1_500
  @lookup_aborted_key {__MODULE__, :lookup_aborted}
  @max_merged_source_candidates 25
  @max_merged_source_depth 5

  @type candidate :: %{
          optional(:device_uid) => String.t() | nil,
          optional(:agent_id) => String.t() | nil,
          optional(:ip) => String.t() | nil,
          optional(:hostname) => String.t() | nil,
          optional(:name) => String.t() | nil,
          optional(:partition) => String.t() | nil,
          optional(:pod_uid) => String.t() | nil,
          optional(:pod_namespace) => String.t() | nil,
          optional(:pod_name) => String.t() | nil,
          optional(:container_id) => String.t() | nil
        }

  @spec resolve(candidate()) :: String.t() | nil
  def resolve(candidate) when is_map(candidate) do
    # Cache the full resolution keyed by the correlation inputs so a burst of
    # events for the same device costs one DB lookup per device (cache miss)
    # rather than one set of DB round-trips per event. The cache is fail-open:
    # on any cache error it runs `resolve_uncached/1` directly.
    resolve_cached(candidate, fn -> resolve_uncached(candidate) end)
  end

  def resolve(_), do: nil

  @doc """
  Resolve an SNMP/interface anomaly to the canonical device that owns the
  persisted interface metric tuple.

  The metric belongs to the polled device. Neither the series key nor the
  polling agent establishes ownership. On a cache miss, an explicit `sr:` hint
  must resolve to a live device or the lookup stops. Without an explicit hint,
  the target IP can identify the device.

  Look for the metric name and interface index under the
  canonical UID, then a distinct original UID, then a bounded set of verified
  merge sources. Each device lookup checks raw metrics before hourly buckets.
  The final target-IP lookup uses only the hourly rollup. Its latest matching
  row must resolve to the established device if one is known.
  """
  # The SNMP/interface path normalizes free-form anomaly payload values
  # (`candidate_value/2`, `normalize_if_index/1`, `canonical_device_uid/1`
  # all accept `term()`), so its input shape is wider than `candidate/0`.
  @type snmp_metric_candidate :: %{
          optional(:device_uid) => term(),
          optional(:target_device_ip) => term(),
          optional(:ip) => term(),
          optional(:partition) => term(),
          optional(:metric_name) => term(),
          optional(:if_index) => term()
        }

  @spec resolve_snmp_interface_metric(snmp_metric_candidate()) :: String.t() | nil
  def resolve_snmp_interface_metric(candidate) when is_map(candidate) do
    case snmp_interface_metric_candidate(candidate) do
      nil ->
        nil

      normalized ->
        resolve_cached(normalized, fn ->
          resolve_snmp_interface_metric_uncached(normalized)
        end)
    end
  end

  def resolve_snmp_interface_metric(_), do: nil

  @doc false
  def snmp_interface_metric_cache_key(candidate) when is_map(candidate) do
    case snmp_interface_metric_candidate(candidate) do
      nil -> nil
      normalized -> DeviceCorrelationCache.cache_key(normalized)
    end
  end

  def snmp_interface_metric_cache_key(_), do: nil

  @doc """
  Cache-backed `(device_uid, if_name)` lookup against
  `platform.discovered_interfaces` for gNMI episode correlation.

  Returns `%{interface_uid: String.t(), if_index: pos_integer() | nil}` on a
  match, or `nil` when inventory has not yet discovered the interface or the
  database is unavailable. Never caches lookup timeouts or database errors.
  """
  @spec resolve_interface_by_name(String.t() | nil, String.t() | nil) ::
          %{interface_uid: String.t(), if_index: pos_integer() | nil} | nil
  def resolve_interface_by_name(device_uid, if_name) do
    with uid when is_binary(uid) <- normalize(device_uid),
         name when is_binary(name) <- normalize(if_name) do
      key = interface_by_name_cache_key(uid, name)

      case DeviceCorrelationCache.lookup(key) do
        {:hit, %{interface_uid: _} = resolved} ->
          resolved

        :negative ->
          nil

        :miss ->
          Process.delete(@lookup_aborted_key)
          resolved = query_interface_by_name(uid, name)

          if Process.delete(@lookup_aborted_key) == true do
            nil
          else
            cache_interface_by_name(key, resolved)
            resolved
          end
      end
    else
      _ -> nil
    end
  rescue
    error ->
      Logger.debug("Interface name correlation lookup failed: #{Exception.message(error)}")
      nil
  end

  @doc false
  def interface_by_name_cache_key(device_uid, if_name) do
    {:interface_by_name, normalize(device_uid), normalize(if_name)}
  end

  @doc false
  @spec resolve_uncached(candidate()) :: String.t() | nil
  def resolve_uncached(candidate) when is_map(candidate) do
    actor = SystemActor.system(:event_writer_device_correlation)
    partition = candidate_value(candidate, :partition)

    with nil <- explicit_device_uid(candidate, actor),
         nil <- device_uid_for_agent(candidate[:agent_id], actor),
         nil <- device_uid_for_workload(candidate, actor),
         nil <- device_uid_for_ip(candidate[:ip], partition, actor),
         nil <- device_uid_for_hostname(candidate[:hostname], partition, actor),
         nil <- device_uid_for_hostname(candidate[:name], partition, actor),
         nil <-
           non_canonical_device_uid_as_hostname(
             candidate[:device_uid] || candidate["device_uid"],
             partition,
             actor
           ) do
      nil
    else
      :ambiguous -> nil
      uid -> uid
    end
  rescue
    error ->
      Logger.debug("Device correlation lookup failed: #{Exception.message(error)}")
      nil
  end

  defp snmp_interface_metric_candidate(candidate) do
    metric_name = candidate_value(candidate, :metric_name)
    if_index = normalize_if_index(candidate_raw_value(candidate, :if_index))

    target_device_ip =
      candidate_value(candidate, :target_device_ip) || candidate_value(candidate, :ip)

    raw_device_uid = canonical_device_uid(candidate_value(candidate, :device_uid))
    partition = candidate_value(candidate, :partition)

    has_target? = is_binary(target_device_ip) and target_device_ip != ""
    has_canonical_device? = canonical_device_uid?(raw_device_uid)

    if metric_name && if_index && (has_target? || has_canonical_device?) do
      %{
        device_uid: raw_device_uid,
        target_device_ip: target_device_ip,
        ip: target_device_ip,
        partition: partition,
        metric_name: metric_name,
        if_index: if_index
      }
    end
  end

  defp resolve_snmp_interface_metric_uncached(candidate) do
    actor = SystemActor.system(:event_writer_device_correlation)
    canonical_hint = snmp_metric_canonical_hint(candidate, actor)

    cond do
      canonical_device_uid?(candidate.device_uid) and is_nil(canonical_hint) ->
        nil

      is_binary(canonical_hint) ->
        lookup_snmp_metric_by_hint(candidate, canonical_hint, actor) ||
          lookup_snmp_metric_by_raw_device(candidate, canonical_hint, actor) ||
          lookup_snmp_metric_by_merged_sources(candidate, canonical_hint, actor) ||
          lookup_snmp_metric_by_target(candidate, canonical_hint, actor)

      true ->
        lookup_snmp_metric_by_target(candidate, nil, actor)
    end
  rescue
    error ->
      Logger.debug("SNMP metric tuple correlation lookup failed: #{Exception.message(error)}")
      nil
  end

  defp lookup_snmp_metric_by_hint(candidate, canonical_hint, actor) do
    query_snmp_metric_by_device(candidate, canonical_hint, actor) ||
      query_snmp_metric_hourly_by_device(candidate, canonical_hint, actor)
  end

  defp lookup_snmp_metric_by_raw_device(
         %{device_uid: "sr:" <> _ = raw_uid} = candidate,
         canonical_hint,
         actor
       )
       when is_binary(canonical_hint) and raw_uid != canonical_hint do
    query_snmp_metric_by_device(candidate, raw_uid, actor) ||
      query_snmp_metric_hourly_by_device(candidate, raw_uid, actor)
  end

  defp lookup_snmp_metric_by_raw_device(_candidate, _canonical_hint, _actor), do: nil

  defp lookup_snmp_metric_by_target(
         %{target_device_ip: target_device_ip} = candidate,
         canonical_hint,
         actor
       )
       when is_binary(target_device_ip) do
    query_snmp_metric_hourly_by_target(candidate, canonical_hint, actor)
  end

  defp lookup_snmp_metric_by_target(_candidate, _canonical_hint, _actor), do: nil

  # `platform.timeseries_metrics` is not rewritten on merge and has no index on
  # `target_device_ip`, so during the hourly continuous aggregate lag window a
  # pre-merge row without a source hint needs an indexed `merge_audit.to_device_id`
  # lookup plus `idx_timeseries_metrics_device_if_metric_time`. Each source UID
  # is re-verified with `resolve_live_canonical_uid/2` so reversed/unmerged
  # edges can never cross-attribute an unrelated live device.
  defp lookup_snmp_metric_by_merged_sources(candidate, canonical_hint, actor) do
    find_snmp_metric_in_merged_sources(
      candidate,
      canonical_hint,
      [canonical_hint],
      MapSet.new([canonical_hint]),
      @max_merged_source_depth,
      @max_merged_source_candidates,
      actor
    )
  end

  defp find_snmp_metric_in_merged_sources(_cand, _hint, _frontier, _seen, 0, _budget, _actor),
    do: nil

  defp find_snmp_metric_in_merged_sources(_cand, _hint, [], _seen, _depth, _budget, _actor),
    do: nil

  defp find_snmp_metric_in_merged_sources(_cand, _hint, _frontier, _seen, _depth, budget, _actor)
       when budget <= 0,
       do: nil

  defp find_snmp_metric_in_merged_sources(
         candidate,
         canonical_hint,
         frontier,
         seen,
         depth,
         budget,
         actor
       ) do
    sources =
      frontier
      |> merged_source_device_uids(budget)
      |> Enum.reject(&MapSet.member?(seen, &1))

    if sources == [] do
      nil
    else
      case scan_merged_sources_for_snmp_metric(candidate, canonical_hint, sources, actor) do
        {:found, uid} ->
          uid

        {:continue, confirmed} ->
          next_seen = Enum.reduce(sources, seen, &MapSet.put(&2, &1))

          find_snmp_metric_in_merged_sources(
            candidate,
            canonical_hint,
            confirmed,
            next_seen,
            depth - 1,
            budget - length(sources),
            actor
          )
      end
    end
  end

  defp scan_merged_sources_for_snmp_metric(candidate, canonical_hint, sources, actor) do
    Enum.reduce_while(sources, {:continue, []}, fn source_uid, {:continue, confirmed} ->
      if Process.get(@lookup_aborted_key) == true do
        {:halt, {:found, nil}}
      else
        check_merged_source_for_snmp_metric(
          candidate,
          canonical_hint,
          source_uid,
          confirmed,
          actor
        )
      end
    end)
  end

  defp check_merged_source_for_snmp_metric(
         candidate,
         canonical_hint,
         source_uid,
         confirmed,
         actor
       ) do
    if resolve_live_canonical_uid(source_uid, actor) == canonical_hint do
      case query_snmp_metric_raw_by_device(candidate, source_uid) ||
             query_snmp_metric_hourly_raw_by_device(candidate, source_uid) do
        uid when is_binary(uid) -> {:halt, {:found, canonical_hint}}
        nil -> {:cont, {:continue, [source_uid | confirmed]}}
      end
    else
      {:cont, {:continue, confirmed}}
    end
  end

  defp merged_source_device_uids(frontier, limit) do
    caller = {__MODULE__, :merged_source_device_uids}

    sql = """
    SELECT from_device_id
    FROM platform.merge_audit
    WHERE to_device_id = ANY($1)
      AND (reason IS NULL OR reason <> 'unmerge')
    GROUP BY from_device_id
    ORDER BY max(created_at) DESC NULLS LAST, from_device_id ASC
    LIMIT $2
    """

    case bounded_lookup(:merged_source_device_uids, fn ->
           Repo.query(sql, [frontier, limit],
             timeout: @lookup_timeout_ms,
             telemetry_options: [caller: caller, timeout_ms: @lookup_timeout_ms]
           )
         end) do
      {:ok, %{rows: rows}} ->
        rows
        |> Enum.map(fn [uid] -> normalize(uid) end)
        |> Enum.reject(&is_nil/1)

      _ ->
        []
    end
  end

  defp snmp_metric_canonical_hint(%{device_uid: "sr:" <> _ = uid}, actor),
    do: resolve_live_canonical_uid(uid, actor)

  defp snmp_metric_canonical_hint(
         %{target_device_ip: target_device_ip, partition: partition},
         _actor
       )
       when is_binary(target_device_ip) do
    resolve_uncached(%{
      device_uid: target_device_ip,
      ip: target_device_ip,
      partition: partition
    })
  end

  defp snmp_metric_canonical_hint(_candidate, _actor), do: nil

  defp query_snmp_metric_by_device(candidate, device_uid, actor) do
    candidate
    |> query_snmp_metric_raw_by_device(device_uid)
    |> resolve_snmp_metric_uid(actor)
  end

  defp query_snmp_metric_hourly_by_device(candidate, device_uid, actor) do
    candidate
    |> query_snmp_metric_hourly_raw_by_device(device_uid)
    |> resolve_snmp_metric_uid(actor)
  end

  defp query_snmp_metric_raw_by_device(candidate, device_uid) do
    query_snmp_metric_raw_device_uid(
      """
      SELECT device_id
      FROM platform.timeseries_metrics
      WHERE device_id = $1
        AND metric_name = $2
        AND if_index = $3
        AND ($4::text IS NULL OR partition = $4)
        AND timestamp >= now() - INTERVAL '48 hours'
        AND NULLIF(btrim(device_id), '') IS NOT NULL
      ORDER BY timestamp DESC
      LIMIT 1
      """,
      [device_uid, candidate.metric_name, candidate.if_index, candidate.partition]
    )
  end

  defp query_snmp_metric_hourly_raw_by_device(candidate, device_uid) do
    query_snmp_metric_raw_device_uid(
      """
      SELECT device_id
      FROM platform.timeseries_metrics_interface_hourly
      WHERE device_id = $1
        AND metric_name = $2
        AND if_index = $3
        AND ($4::text IS NULL OR partition = $4)
        AND NULLIF(btrim(device_id), '') IS NOT NULL
      ORDER BY bucket DESC
      LIMIT 1
      """,
      [device_uid, candidate.metric_name, candidate.if_index, candidate.partition]
    )
  end

  defp query_snmp_metric_hourly_by_target(candidate, canonical_hint, actor) do
    """
    SELECT device_id
    FROM platform.timeseries_metrics_interface_hourly
    WHERE target_device_ip = $1
      AND metric_name = $2
      AND if_index = $3
      AND ($4::text IS NULL OR partition = $4)
      AND NULLIF(btrim(device_id), '') IS NOT NULL
    ORDER BY bucket DESC
    LIMIT 1
    """
    |> query_snmp_metric_raw_device_uid([
      candidate.target_device_ip,
      candidate.metric_name,
      candidate.if_index,
      candidate.partition
    ])
    |> resolve_snmp_metric_uid(actor)
    |> match_canonical_hint(canonical_hint)
  end

  defp match_canonical_hint(uid, nil), do: uid
  defp match_canonical_hint(uid, canonical_hint) when uid == canonical_hint, do: uid
  defp match_canonical_hint(_uid, _canonical_hint), do: nil

  defp query_snmp_metric_raw_device_uid(sql, params) do
    caller = {__MODULE__, :snmp_metric_device_uid}

    case bounded_lookup(:snmp_metric_device_uid, fn ->
           Repo.query(sql, params,
             timeout: @lookup_timeout_ms,
             telemetry_options: [caller: caller, timeout_ms: @lookup_timeout_ms]
           )
         end) do
      {:ok, %{rows: [[device_uid] | _]}} -> normalize(device_uid)
      _ -> nil
    end
  end

  defp query_interface_by_name(device_uid, if_name) do
    caller = {__MODULE__, :interface_by_name}

    sql = """
    SELECT interface_uid, if_index
    FROM platform.discovered_interfaces
    WHERE device_id = $1
      AND if_name = $2
    ORDER BY timestamp DESC
    LIMIT 1
    """

    case bounded_lookup(:interface_by_name, fn ->
           Repo.query(sql, [device_uid, if_name],
             timeout: @lookup_timeout_ms,
             telemetry_options: [caller: caller, timeout_ms: @lookup_timeout_ms]
           )
         end) do
      {:ok, %{rows: [[interface_uid, if_index] | _]}} ->
        case normalize(interface_uid) do
          nil -> nil
          uid -> %{interface_uid: uid, if_index: normalize_if_index(if_index)}
        end

      {:ok, %{rows: []}} ->
        nil

      _ ->
        Process.put(@lookup_aborted_key, true)
        nil
    end
  end

  defp cache_interface_by_name(key, %{interface_uid: _} = resolved) do
    DeviceCorrelationCache.put_value(key, resolved)
  end

  defp cache_interface_by_name(key, nil) do
    DeviceCorrelationCache.put(key, nil)
  end

  defp resolve_snmp_metric_uid(nil, _actor), do: nil

  defp resolve_snmp_metric_uid(device_uid, actor),
    do: resolve_live_canonical_uid(device_uid, actor)

  defp explicit_device_uid(candidate, actor) do
    case normalize(candidate[:device_uid] || candidate["device_uid"]) do
      nil ->
        nil

      # A UID may be the only anchor. Follow redirects even when the source
      # row has been purged, without imposing the SNMP live-target check.
      "sr:" <> _ = uid ->
        follow_canonical_uid(uid, actor)

      uid ->
        case bounded_lookup(:device_get_by_uid, fn ->
               Device.get_by_uid(uid, false, actor: actor)
             end) do
          {:ok, %Device{uid: resolved}} -> resolved
          _ -> nil
        end
    end
  end

  defp device_uid_for_agent(nil, _actor), do: nil

  defp device_uid_for_agent(agent_id, actor) do
    agent_id = normalize(agent_id)

    if is_nil(agent_id) do
      nil
    else
      case bounded_lookup(:agent_get_by_uid, fn -> Agent.get_by_uid(agent_id, actor: actor) end) do
        {:ok, %Agent{device_uid: uid}} when is_binary(uid) and uid != "" ->
          resolve_live_canonical_uid(uid, actor)

        _ ->
          nil
      end
    end
  end

  defp device_uid_for_ip(nil, _partition, _actor), do: nil

  defp device_uid_for_ip(ip, partition, actor) do
    ip = normalize(ip)

    if is_nil(ip) do
      nil
    else
      partition = normalize(partition) || "default"

      keys =
        if is_binary(partition) and partition != "" do
          [%{kind: :partition_ip, value: "#{partition}:#{ip}"}, %{kind: :ip, value: ip}]
        else
          [%{kind: :ip, value: ip}]
        end

      # Confirmed aliases only: the answer is cached and keys alerts and findings to a
      # device, so an unconfirmed detected alias must not decide it.
      case bounded_lookup(:ip_canonical_device, fn ->
             DeviceLookup.get_canonical_device(keys,
               actor: actor,
               ip_hint: ip,
               use_cache: false,
               confirmed_aliases_only: true
             )
           end) do
        {:ok, %{record: %{canonical_device_id: uid}}} when is_binary(uid) and uid != "" -> uid
        _ -> nil
      end
    end
  end

  defp device_uid_for_workload(candidate, actor) do
    partition = candidate_value(candidate, :partition) || "default"

    workload_device_uid(candidate, partition, actor)
  end

  defp workload_device_uid(candidate, partition, actor) do
    cond do
      pod_uid = candidate_value(candidate, :pod_uid) ->
        query_workload_device_uid(
          """
          SELECT agent.device_uid
          FROM platform.workload_identity_current AS workload
          JOIN platform.ocsf_agents AS agent
            ON agent.uid = workload.agent_id
          WHERE workload.partition = $1
            AND workload.pod_uid = $2
            AND NULLIF(btrim(agent.device_uid), '') IS NOT NULL
          ORDER BY workload.observed_at DESC, workload.updated_at DESC
          LIMIT 1
          """,
          [partition, pod_uid],
          actor
        )

      pod_namespace = candidate_value(candidate, :pod_namespace) ->
        case candidate_value(candidate, :pod_name) do
          nil ->
            nil

          pod_name ->
            query_workload_device_uid(
              """
              SELECT agent.device_uid
              FROM platform.workload_identity_current AS workload
              JOIN platform.ocsf_agents AS agent
                ON agent.uid = workload.agent_id
              WHERE workload.partition = $1
                AND workload.pod_namespace = $2
                AND workload.pod_name = $3
                AND NULLIF(btrim(agent.device_uid), '') IS NOT NULL
              ORDER BY workload.observed_at DESC, workload.updated_at DESC
              LIMIT 1
              """,
              [partition, pod_namespace, pod_name],
              actor
            )
        end

      container_id = candidate_value(candidate, :container_id) ->
        query_workload_device_uid(
          """
          SELECT agent.device_uid
          FROM platform.workload_identity_current AS workload
          JOIN platform.ocsf_agents AS agent
            ON agent.uid = workload.agent_id
          WHERE workload.partition = $1
            AND workload.container_id = $2
            AND NULLIF(btrim(agent.device_uid), '') IS NOT NULL
          ORDER BY workload.observed_at DESC, workload.updated_at DESC
          LIMIT 1
          """,
          [partition, container_id],
          actor
        )

      true ->
        nil
    end
  end

  defp query_workload_device_uid(sql, params, actor) do
    caller = {__MODULE__, :workload_device_uid}

    case bounded_lookup(:workload_device_uid, fn ->
           Repo.query(sql, params,
             timeout: @lookup_timeout_ms,
             telemetry_options: [caller: caller, timeout_ms: @lookup_timeout_ms]
           )
         end) do
      {:ok, %{rows: [[device_uid] | _]}} ->
        case normalize(device_uid) do
          nil -> nil
          uid -> resolve_live_canonical_uid(uid, actor)
        end

      _ ->
        nil
    end
  end

  defp follow_canonical_uid("sr:" <> _ = uid, actor) do
    case bounded_lookup(:follow_canonical_device_id, fn ->
           Resolver.resolve_canonical_device_id(uid, actor)
         end) do
      {:ok, canonical_id} when is_binary(canonical_id) -> canonical_id
      _ -> nil
    end
  end

  # Follow merge redirects and require a live canonical target. On the common
  # path (a live device or a non-merged tombstone) this performs a single
  # `Device.get_by_uid/3` read; only merged or missing rows traverse
  # `Resolver.resolve_canonical_device_id/2`.
  defp resolve_live_canonical_uid("sr:" <> _ = uid, actor) do
    case bounded_lookup(:follow_canonical_device_id, fn ->
           do_resolve_live_canonical_uid(uid, actor)
         end) do
      {:ok, live_uid} -> live_uid
      _ -> nil
    end
  end

  defp resolve_live_canonical_uid(uid, _actor), do: uid

  defp do_resolve_live_canonical_uid(uid, actor) do
    case Device.get_by_uid(uid, true, actor: actor) do
      {:ok, %Device{deleted_at: nil, uid: live_uid}} ->
        {:ok, live_uid}

      {:ok, %Device{deleted_reason: "merged"}} ->
        follow_and_verify_live_uid(uid, actor)

      {:ok, %Device{}} ->
        {:ok, nil}

      {:ok, nil} ->
        follow_and_verify_live_uid(uid, actor)

      {:error, error} ->
        if not_found?(error), do: follow_and_verify_live_uid(uid, actor), else: {:error, error}
    end
  end

  defp follow_and_verify_live_uid(uid, actor) do
    with {:ok, canonical_id} when is_binary(canonical_id) <-
           Resolver.resolve_canonical_device_id(uid, actor) do
      if canonical_id == uid do
        {:ok, nil}
      else
        verify_live_device_uid(canonical_id, actor)
      end
    end
  end

  defp verify_live_device_uid(device_uid, actor) do
    case Device.get_by_uid(device_uid, true, actor: actor) do
      {:ok, %Device{deleted_at: nil, uid: live_uid}} -> {:ok, live_uid}
      {:ok, %Device{}} -> {:ok, nil}
      {:ok, nil} -> {:ok, nil}
      {:error, error} -> if not_found?(error), do: {:ok, nil}, else: {:error, error}
    end
  end

  defp not_found?(%Ash.Error.Query.NotFound{}), do: true

  defp not_found?(%Ash.Error.Invalid{errors: errors}),
    do: errors != [] and Enum.all?(errors, &not_found?/1)

  defp not_found?(_error), do: false

  defp device_uid_for_hostname(nil, _partition, _actor), do: nil

  defp device_uid_for_hostname(hostname, partition, actor) do
    hostname = normalize(hostname)

    cond do
      is_nil(hostname) ->
        nil

      String.starts_with?(hostname, "sr:") ->
        explicit_device_uid(%{device_uid: hostname}, actor)

      true ->
        case bounded_lookup(:hostname_device_get_by_uid, fn ->
               Device.get_by_uid(hostname, false, actor: actor)
             end) do
          {:ok, %Device{uid: uid}} ->
            uid

          _ ->
            lookup_device_by_hostname(hostname, partition, actor)
        end
    end
  end

  defp non_canonical_device_uid_as_hostname(uid, partition, actor) do
    case normalize(uid) do
      nil -> nil
      "sr:" <> _ -> nil
      hostname -> lookup_device_by_hostname(hostname, partition, actor)
    end
  end

  defp lookup_device_by_hostname(hostname, partition, actor) do
    Device
    |> Ash.Query.for_read(:read, %{include_deleted: false})
    |> Ash.Query.filter(expr(hostname == ^hostname or name == ^hostname))
    |> maybe_filter_partition(partition)
    |> Ash.Query.limit(2)
    |> then(fn query ->
      bounded_lookup(:lookup_device_by_hostname, fn -> Ash.read(query, actor: actor) end)
    end)
    |> case do
      {:ok, [%Device{uid: uid}]} ->
        uid

      {:ok, %{results: [%Device{uid: uid}]}} ->
        uid

      {:ok, [_first, _second | _]} ->
        emit_ambiguous_name()
        :ambiguous

      {:ok, %{results: [_first, _second | _]}} ->
        emit_ambiguous_name()
        :ambiguous

      _ ->
        nil
    end
  end

  defp maybe_filter_partition(query, partition) when is_binary(partition) do
    Ash.Query.filter(query, expr(partition == ^partition))
  end

  defp maybe_filter_partition(query, _partition), do: query

  defp emit_ambiguous_name do
    :telemetry.execute(
      [:serviceradar, :event_writer, :device_correlation, :cache],
      %{count: 1},
      %{result: :ambiguous_name}
    )
  end

  defp resolve_cached(candidate, resolver) do
    key = DeviceCorrelationCache.cache_key(candidate)

    case DeviceCorrelationCache.lookup(key) do
      {:hit, uid} ->
        :telemetry.execute(
          [:serviceradar, :event_writer, :device_correlation, :cache],
          %{count: 1},
          %{result: :hit}
        )

        uid

      :negative ->
        :telemetry.execute(
          [:serviceradar, :event_writer, :device_correlation, :cache],
          %{count: 1},
          %{result: :negative_hit}
        )

        nil

      :miss ->
        :telemetry.execute(
          [:serviceradar, :event_writer, :device_correlation, :cache],
          %{count: 1},
          %{result: :miss}
        )

        Process.delete(@lookup_aborted_key)
        uid = resolver.()

        if Process.delete(@lookup_aborted_key) == true do
          nil
        else
          DeviceCorrelationCache.put(key, uid)
          uid
        end
    end
  end

  defp bounded_lookup(operation, fun) when is_atom(operation) and is_function(fun, 0) do
    if Process.get(@lookup_aborted_key) == true do
      nil
    else
      caller = {__MODULE__, operation}

      if Repo.in_transaction?() do
        # Execute inline on the caller's active transaction connection so we
        # never check out a nested pool connection (or self-deadlock on the
        # single Ecto sandbox connection).
        handle_lookup_result(caller, operation, run_lookup(fun))
      else
        bounded_task_lookup(caller, operation, fun)
      end
    end
  end

  defp bounded_task_lookup(caller, operation, fun) do
    task =
      Task.async(fn ->
        Process.set_label(caller)
        run_lookup(fun)
      end)

    case Task.yield(task, @lookup_timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} ->
        handle_lookup_result(caller, operation, result)

      {:exit, reason} ->
        lookup_timed_out(caller, operation, {:exit, reason})

      nil ->
        lookup_timed_out(caller, operation, :timeout)
    end
  end

  defp run_lookup(fun) do
    fun.()
  rescue
    error in DBConnection.ConnectionError -> {:error, error}
  end

  defp handle_lookup_result(caller, operation, {:error, error}) do
    if connection_error?(error) do
      lookup_timed_out(caller, operation, error)
    else
      {:error, error}
    end
  end

  defp handle_lookup_result(_caller, _operation, result), do: result

  defp connection_error?(%DBConnection.ConnectionError{}), do: true

  defp connection_error?(%{error: error}) when is_binary(error) do
    String.contains?(error, "DBConnection.ConnectionError") or
      String.contains?(error, "timed out")
  end

  defp connection_error?(%{error: error}), do: connection_error?(error)

  defp connection_error?(%{errors: errors}) when is_list(errors),
    do: Enum.any?(errors, &connection_error?/1)

  defp connection_error?(_), do: false

  defp lookup_timed_out(caller, operation, reason) do
    Process.put(@lookup_aborted_key, true)
    RuntimeMetrics.record(:other_results, :timeout, %{count: 1})

    :telemetry.execute(
      [:serviceradar, :event_writer, :device_correlation, :lookup_timeout],
      %{count: 1},
      %{caller: caller, operation: operation, reason: reason}
    )

    Logger.warning(
      "Device correlation lookup timed out (#{inspect(caller)}): " <>
        inspect(reason, limit: 10, printable_limit: 500),
      caller: inspect(caller),
      operation: operation
    )

    nil
  end

  defp normalize(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize(_), do: nil

  defp normalize_if_index(value) when is_integer(value) and value > 0, do: value

  defp normalize_if_index(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {integer, ""} when integer > 0 -> integer
      _ -> nil
    end
  end

  defp normalize_if_index(_value), do: nil

  defp canonical_device_uid?("sr:" <> _), do: true
  defp canonical_device_uid?(_), do: false

  defp canonical_device_uid("sr:" <> _ = uid), do: uid
  defp canonical_device_uid(_), do: nil

  defp candidate_value(candidate, key) when is_map(candidate) do
    normalize(candidate[key] || candidate[to_string(key)])
  end

  defp candidate_raw_value(candidate, key) when is_map(candidate) do
    candidate[key] || candidate[to_string(key)]
  end
end
