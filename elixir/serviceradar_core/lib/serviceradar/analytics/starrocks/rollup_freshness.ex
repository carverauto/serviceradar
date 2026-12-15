defmodule ServiceRadar.Analytics.StarRocks.RollupFreshness do
  @moduledoc """
  Guards hourly-rollup reads against stale async materialized views.

  The `*_hourly` views come from `priv/starrocks/0017`, which replaces the
  unpartitioned ones of `0005` and `0016` with views partitioned by day; the
  trace rollups `traces_stats_5m` and `spans_red_1h` from `0022`, and the MTR
  rollups `mtr_hops_hourly` and `mtr_destination_hourly` from `0025` (the
  destination view rebuilt by `0028` for trace/hop event-day alignment), are built
  the same way and gated the same way. They refresh on a schedule matched to
  their bucket width (`0038`: every 5 minutes for the hourly views, every minute
  for the 5-minute one), so a reader must verify the view has caught up before
  trusting it: an unrefreshed view returns short counts with no error.

  A recent, healthy refresh job (started within the view's cadence plus 90
  seconds of execution slack, plus the cache TTL) is required alongside the
  view's lag behind its own source table. This catches failed refreshes and
  late rows that bucket maxima alone cannot detect. Healthy states for the
  newest refresh job are a finished
  SUCCESS, MERGED or SKIPPED (nothing new to refresh), or a job still PENDING
  or RUNNING, during which the view keeps serving its last completed refresh.
  An inactive view, a FAILED job, or a job past the age bound is unhealthy.
  The cadences below must match the newest `REFRESH ASYNC EVERY` in
  `priv/starrocks`. A gate stricter than the
  schedule would send every rollup read to the raw table. MV-only views with no
  raw-table fallback, such as `horizon_isp_accountability_mv` (`0045`), are
  intentionally omitted from `@sources` and pass straight through `settle/3`.
  After that health check, a source table holding no rows reads as fresh.
  A probe that answers and shows the view stale or unhealthy routes the query
  to the StarRocks raw table, never CNPG.

  A probe that does not answer -- a transport error, a timeout, a raise or
  exit, or a result that cannot be read -- says nothing about the view. During
  a compute-node or Frontend restart every probe fails, and reading that as
  stale turned long-window dashboard reads into raw scans of months of rows
  against a warehouse that was already recovering. So a failed probe reuses
  the last verdict a complete set of probes reached for the view, for up to
  15 minutes after a probe last answered for it, and logs a warning. A verdict
  rebuilt entirely from cached marks does not extend that window. A refresh
  probe that returns no row, or a row whose activity cannot be read, whose
  state is not one StarRocks reports for a refresh job, or whose age is not a
  non-negative elapsed time, has not answered; a readable inactive, FAILED or old refresh has. Only
  without such a verdict does the failure read as stale. The bound keeps a
  long outage from serving a view whose refreshes may have stopped with it;
  it is small against the hours the staleness threshold counts.

  Both marks are read on the same grain: `bucket` is `date_trunc('hour', ...)`
  for the hourly views and `time_slice(..., INTERVAL 5 MINUTE)` for
  `traces_stats_5m`, so the source mark is floored to that view's bucket width
  before diffing. The threshold therefore counts whole buckets the view is
  behind -- not the minutes that have elapsed inside the newest bucket, which a
  caught-up view accrues anyway and which would otherwise report it stale for
  most of every bucket.

  The Frontend is queried over the MySQL text protocol and `MySQL.to_postgrex/1`
  passes cells through untouched, so a `DATETIME` arrives as whatever MyXQL
  decoded -- a struct or an ISO8601 binary. Both are accepted, the same shapes
  `LogEventConsumers` already normalizes off this seam; treating a binary as
  unreadable would silently disable every rollup.

  Both probes are bounded to a recent window so StarRocks prunes to the newest
  day partitions instead of scanning a year of them. The source window reaches
  back twice the sum of the staleness threshold and one bucket width; a source
  table with no rows inside it has nothing a view could be lagging, so it reads
  as fresh, like an empty table. The view window starts a further threshold
  before the floored source cutoff, the oldest bucket a caught-up view can
  hold, so bounding it never turns a fresh verdict stale. The bound is on the
  view's `day` partition column, because a predicate on `bucket` prunes nothing.

  `RollupFreshnessCache` holds each mark for `rollup_cache_ttl_seconds` so the
  queries of one dashboard render share a pair of probes, and holds the last
  verdict for the failed-probe fallback; a ttl of 0 disables both. Callers inject the
  transport with `:query`, the arity-1 seam the readers already use; otherwise
  probes go through `Query.execute/1` like every other statement.

  The gate sits in the request path, so it never raises: a probe or cache
  lookup that throws or exits is logged and handled as a failed probe.
  """

  alias ServiceRadar.Analytics.StarRocks
  alias ServiceRadar.Analytics.StarRocks.Env
  alias ServiceRadar.Analytics.StarRocks.Query
  alias ServiceRadar.Analytics.StarRocks.RollupFreshnessCache

  require Logger

  # dataset => {materialized view, source table, source time column, bucket
  # width in minutes, refresh cadence in seconds (priv/starrocks/0038)}
  @sources %{
    flows: {"ocsf_network_activity_hourly", "ocsf_network_activity", "time", 60, 300},
    disk_hourly: {"timeseries_metrics_disk_hourly", "timeseries_metrics", "timestamp", 60, 300},
    interface_hourly:
      {"timeseries_metrics_interface_hourly", "timeseries_metrics", "timestamp", 60, 300},
    metrics: {"timeseries_metrics_hourly", "timeseries_metrics", "timestamp", 60, 300},
    events: {"events_hourly", "events", "time", 60, 300},
    traces_stats: {"traces_stats_5m", "otel_traces", "timestamp", 5, 60},
    traces_red: {"spans_red_1h", "otel_traces", "timestamp", 60, 300},
    mtr_hops: {"mtr_hops_hourly", "mtr_hops", "time", 60, 300},
    # The destination view is built over a join, but its buckets are the trace
    # hours (a row exists for every hour with any trace), so its source mark is
    # mtr_traces' newest row, not the join's.
    mtr_destination: {"mtr_destination_hourly", "mtr_traces", "time", 60, 300}
  }

  # How long a scheduled refresh may run past its cadence before the view is
  # treated as having missed it.
  @refresh_slack_seconds 90

  # How long a verdict reached by answered probes stands in for probes that
  # fail (see the moduledoc).
  @failed_probe_verdict_max_age_ms to_timeout(minute: 15)

  @spec dataset_for_sql(term()) :: atom() | nil
  def dataset_for_sql(sql) when is_binary(sql) do
    Enum.find_value(@sources, fn {dataset, {mv, _raw, _column, _grain, _cadence}} ->
      if String.contains?(sql, Env.table(mv)), do: dataset
    end)
  end

  def dataset_for_sql(_sql), do: nil

  @doc """
  Settles a compiled StarRocks translation against the freshness gate.

  Materialized views refresh on a bounded schedule, so a view the
  compiler actually picked has to be checked before its rows are served: an
  unrefreshed view returns short counts with no error. Only the compiled SQL
  knows whether a rollup was chosen, so this runs after compilation -- a query
  that reads no `_hourly` view costs no round trip. A stale view is recompiled
  through `retranslate` in `starrocks_raw` mode, never against CNPG.
  """
  @spec settle(map(), term(), (String.t() -> {:ok, map()} | {:error, term()})) ::
          {:ok, map(), term()} | {:error, term()}
  def settle(translation, mode, retranslate)

  def settle(%{"sql" => sql} = translation, "starrocks", retranslate) when is_binary(sql) do
    case dataset_for_sql(sql) do
      nil ->
        {:ok, translation, "starrocks"}

      dataset ->
        if fresh?(dataset) do
          {:ok, translation, "starrocks"}
        else
          with {:ok, raw} <- retranslate.("starrocks_raw") do
            {:ok, raw, "starrocks_raw"}
          end
        end
    end
  end

  def settle(translation, mode, _retranslate), do: {:ok, translation, mode}

  @spec stale_after_seconds(keyword()) :: non_neg_integer()
  def stale_after_seconds(opts \\ []) do
    Keyword.get_lazy(opts, :stale_after_seconds, fn ->
      :serviceradar_core
      |> Application.get_env(StarRocks, [])
      |> Keyword.get(:rollup_stale_after_seconds, Env.default_rollup_stale_after_seconds())
    end)
  end

  @spec fresh?(atom(), keyword()) :: boolean()
  def fresh?(dataset, opts \\ [])

  def fresh?(dataset, opts) when is_atom(dataset) and is_list(opts) do
    case Map.get(@sources, dataset) do
      {_mv, _raw, _column, _grain, cadence} = source ->
        # A verdict is only ever reused for the thresholds it was reached under.
        key = {dataset, :verdict, refresh_max_age(cadence, opts), stale_after_seconds(opts)}

        observed_at = System.monotonic_time()

        case verdict(dataset, source, observed_at, opts) do
          {:ok, fresh, :answered} ->
            RollupFreshnessCache.put(key, fresh, observed_at, @failed_probe_verdict_max_age_ms)

          {:ok, fresh, :cached} ->
            fresh

          {:error, reason} ->
            failed_probe(dataset, key, reason)
        end

      nil ->
        false
    end
  rescue
    error -> stale(dataset, error)
  catch
    :exit, reason -> stale(dataset, reason)
  end

  defp stale(dataset, reason) do
    Logger.warning("RollupFreshness: treating #{dataset} rollup as stale",
      reason: inspect(reason, limit: 10, printable_limit: 500)
    )

    false
  end

  # `{:ok, fresh, source}` when every probe it needed answered, `{:error,
  # reason}` when one did not. `source` is `:answered` when at least one probe
  # answered on this call and `:cached` when every answer came from the cache,
  # so only a call that reached the warehouse renews the reuse window.
  defp verdict(dataset, {mv, raw, column, grain, cadence}, observed_at, opts) do
    run = runner(opts)

    case refresh_healthy(run, dataset, mv, cadence, observed_at, opts) do
      {:ok, true, source} ->
        with {:ok, fresh, marks} <-
               caught_up(run, dataset, mv, raw, column, grain, observed_at, opts),
             do: {:ok, fresh, answered(source, marks)}

      other ->
        other
    end
  rescue
    error -> {:error, error}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp failed_probe(dataset, key, reason) do
    case RollupFreshnessCache.fetch(key) do
      {:ok, fresh} ->
        Logger.warning(
          "RollupFreshness: #{dataset} probe failed; reusing its last verdict " <>
            "(#{if fresh, do: "fresh", else: "stale"})",
          reason: inspect(reason, limit: 10, printable_limit: 500)
        )

        fresh

      :miss ->
        stale(dataset, reason)
    end
  end

  # Bucket maxima cannot detect a failed refresh or missing late rows within
  # the newest bucket. Scheduled views must also have a recent, healthy
  # refresh job. Probe metadata rather than scanning the raw table a second
  # time. Each view's schedule gets 90 seconds of execution slack. Cache age
  # adds at most its configured TTL. A failed, inactive or old refresh selects
  # raw SQL; a missing or unreadable row is a probe that did not answer.
  #
  # StarRocks (4.1) reports the newest refresh job here: LAST_REFRESH_STATE is
  # its finished state, or PENDING/RUNNING while it is still in flight, and
  # LAST_REFRESH_START_TIME is that job's creation time
  # (ShowMaterializedViewStatus.fromTaskRuns). A scheduled refresh therefore
  # reads PENDING or RUNNING for a moment every cadence while the view still
  # serves its last completed refresh, and SKIPPED when there was nothing new
  # to refresh. Of the finished states, StarRocks itself counts SUCCESS, MERGED
  # and SKIPPED as successes (TaskRunState.isSuccessState); FAILED is the only
  # failure. So every state but FAILED is healthy within the age bound, and
  # for an in-flight job the age measures how long it has been in flight: one
  # stuck past its cadence plus slack reads as unhealthy.
  @healthy_refresh_states ~w(SUCCESS MERGED SKIPPED PENDING RUNNING)
  @refresh_states ["FAILED" | @healthy_refresh_states]

  defp refresh_healthy(run, dataset, mv, cadence, observed_at, opts) do
    sql = """
    SELECT IS_ACTIVE, LAST_REFRESH_STATE,
      TIMESTAMPDIFF(SECOND, LAST_REFRESH_START_TIME, CURRENT_TIMESTAMP())
    FROM information_schema.materialized_views
    WHERE TABLE_SCHEMA = '#{Env.config()[:database]}' AND TABLE_NAME = '#{mv}'
    """

    max_age = refresh_max_age(cadence, opts)
    key = {dataset, :refresh, max_age}

    case RollupFreshnessCache.fetch(key) do
      {:ok, healthy} ->
        {:ok, healthy, :cached}

      :miss ->
        result = run.(sql)

        case healthy_refresh(result, max_age) do
          {:ok, healthy} -> {:ok, RollupFreshnessCache.put(key, healthy, observed_at), :answered}
          :error -> {:error, {:refresh_probe, result}}
        end
    end
  end

  defp refresh_max_age(cadence, opts),
    do: Keyword.get(opts, :refresh_stale_after_seconds, cadence + @refresh_slack_seconds)

  defp healthy_refresh({:ok, %{rows: [[active, state, age]]}}, max_age)
       when state in @refresh_states and is_integer(age) and age >= 0 do
    case active_flag(active) do
      {:ok, active?} ->
        {:ok, active? and state in @healthy_refresh_states and age <= max_age}

      :error ->
        :error
    end
  end

  defp healthy_refresh(_result, _max_age), do: :error

  defp active_flag(value) when value in [true, "true", "TRUE", 1], do: {:ok, true}
  defp active_flag(value) when value in [false, "false", "FALSE", 0], do: {:ok, false}
  defp active_flag(_value), do: :error

  # Only rows eligible for each view advance its mark. A deployment with CPU
  # samples but no SNMP counters would otherwise scan raw history indefinitely.
  defp source_filter(:interface_hourly) do
    " AND device_id IS NOT NULL AND metric_type = 'snmp' AND if_index IS NOT NULL AND COALESCE(is_delta, false) = false"
  end

  defp source_filter(:disk_hourly) do
    " AND device_id IS NOT NULL AND metric_type = 'sysmon.disk' AND get_json_string(tags, '$.mount_point') IS NOT NULL"
  end

  defp source_filter(_dataset), do: ""

  defp caught_up(run, dataset, mv, raw, column, grain, observed_at, opts) do
    stale_after = stale_after_seconds(opts)
    {lookback, source_since, view_day} = windows(grain, stale_after)

    raw_sql =
      "SELECT MAX(`#{column}`) FROM #{Env.table(raw)} WHERE `#{column}` >= '#{iso(source_since)}'#{source_filter(dataset)}"

    mv_sql =
      "SELECT MAX(`bucket`) FROM #{Env.table(mv)} WHERE `day` >= '#{iso(view_day)}'"

    with {:ok, raw_max, raw_source} <-
           high_water(run, {dataset, :raw, lookback}, raw_sql, observed_at) do
      case raw_max do
        nil ->
          {:ok, true, raw_source}

        raw_max ->
          case high_water(run, {dataset, :mv, lookback}, mv_sql, observed_at) do
            {:ok, %NaiveDateTime{} = mv_max, mv_source} ->
              {:ok, NaiveDateTime.diff(floor_to_grain(raw_max, grain), mv_max) <= stale_after,
               answered(raw_source, mv_source)}

            # An empty view over a source with rows inside the window is lag.
            {:ok, nil, mv_source} ->
              {:ok, false, answered(raw_source, mv_source)}

            {:error, _reason} = error ->
              error
          end
      end
    end
  end

  defp answered(:cached, :cached), do: :cached
  defp answered(_source, _other), do: :answered

  # The source window is twice the sum of the threshold and one bucket width:
  # a row older than that which a successfully refreshed view has not absorbed
  # is not lag the threshold is meant to catch. A view is fresh when its newest bucket is
  # within `stale_after` of the floored source mark, so the oldest bucket a
  # fresh view can hold for a row inside the window is the floored cutoff
  # minus `stale_after`. Reading the view from that bucket's day returns the
  # exact maximum whenever the verdict could be fresh, and nothing or an older
  # bucket -- stale either way -- when it could not.
  defp windows(grain, stale_after) do
    lookback = 2 * (stale_after + grain * 60)

    source_since =
      DateTime.shift(DateTime.truncate(DateTime.utc_now(), :second), second: -lookback)

    view_day =
      source_since
      |> floor_to_grain(grain)
      |> DateTime.shift(second: -stale_after)
      |> then(&%{&1 | hour: 0, minute: 0, second: 0})

    {lookback, source_since, view_day}
  end

  defp iso(%DateTime{} = value), do: DateTime.to_iso8601(value)

  # Each mark is cached under the window it was read with, so a call with a
  # different threshold never reuses a mark bounded for another one.
  defp high_water(run, key, sql, observed_at) do
    case RollupFreshnessCache.fetch(key) do
      {:ok, mark} ->
        {:ok, mark, :cached}

      :miss ->
        case probe(run, sql) do
          {:ok, mark} -> {:ok, RollupFreshnessCache.put(key, mark, observed_at), :answered}
          {:error, _reason} = error -> error
        end
    end
  end

  defp probe(run, sql) do
    case run.(sql) do
      {:ok, %{rows: [[nil]]}} ->
        {:ok, nil}

      {:ok, %{rows: [[value]]} = result} ->
        with :error <- to_naive(value), do: {:error, {:unreadable_mark, result}}

      other ->
        {:error, {:high_water_probe, other}}
    end
  end

  defp to_naive(%NaiveDateTime{} = value), do: {:ok, value}

  defp to_naive(%DateTime{} = value), do: {:ok, DateTime.to_naive(value)}

  defp to_naive(value) when is_binary(value) do
    case NaiveDateTime.from_iso8601(value) do
      {:ok, naive} -> {:ok, naive}
      _ -> :error
    end
  end

  defp to_naive(_value), do: :error

  defp floor_to_grain(%{minute: _} = value, minutes) do
    minute = value.minute - rem(value.minute, minutes)
    %{value | minute: minute, second: 0, microsecond: {0, 0}}
  end

  defp runner(opts) do
    case Keyword.get(opts, :query) do
      fun when is_function(fun, 1) -> fun
      _ -> &Query.execute/1
    end
  end
end
