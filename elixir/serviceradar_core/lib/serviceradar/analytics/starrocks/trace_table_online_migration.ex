defmodule ServiceRadar.Analytics.StarRocks.TraceTableOnlineMigration do
  @moduledoc """
  Online migration of an existing StarRocks warehouse from the `:legacy` trace
  layout to the `:partitioned` trace layout (OpenSpec
  `migrate-starrocks-trace-tables-online`, Phase A of #7183).

  Existing warehouses that applied `priv/starrocks/0022_otel_traces.sql` before
  it shipped the partitioned layout remain on `:legacy`: `otel_traces` sorted
  by `(trace_id, timestamp)` without a `trace_id` bloom filter, and
  `otel_trace_summaries` unpartitioned and keyed by `trace_id` alone. This
  module converts them online, off pod startup (`SchemaMigrator` never invokes
  it), while legacy tables keep serving reads and writes:

    1. **Warehouse-state classification:** inspects `information_schema.tables_config`
       with no state ledger in CNPG or StarRocks, classifying the warehouse as
       `:already_partitioned`, `:migrate`, `:finish_swap` (interrupted between
       swap 1 and swap 2), or `:post_swap_cleanup` (interrupted after swap 2).
    2. **Throttled hourly span backfill:** creates `otel_traces__migrate` and
       `otel_trace_summaries__migrate` from shipped 0022 DDL with cluster
       `replication_num` and operator `traces` retention, then copies in-retention
       spans hour by hour, skipping hours already present on resume.
    3. **Ascending day-by-day summary derivation:** populates
       `otel_trace_summaries__migrate` from `otel_traces__migrate` via
       `TraceSummaries.derive_day/3`, preserving creation-order ownership.
    4. **Pre-cutover catch-up:** runs at least one bounded hourly
       `LEFT ANTI JOIN` pass on `(trace_id, span_id, timestamp)` and re-derives
       touched days until the delta converges below `:catch_up_threshold`.
    5. **Bounded-pause cutover:** acquires `RefreshTraceSummariesWorker`'s
       advisory lock, pauses warehouse span writers cluster-wide via
       `TraceWriteGate` for at most `:pause_bound_ms`, drains in-flight loads,
       runs a final catch-up and affected-day summary derivation, and aborts
       cleanly without swapping (restoring any dropped rollups best-effort and
       resuming writers immediately) if the pause budget is exceeded.
    6. **Atomic swap and cleanup:** drops `traces_stats_5m` and `spans_red_1h`,
       re-checks the pause budget, swaps `otel_traces` and then
       `otel_trace_summaries`, invalidates `TraceLayout` across cluster nodes,
       aligns the `trace_summaries` watermark, resumes writers, runs a final
       post-swap catch-up from swapped-out `otel_traces__migrate` (re-deriving
       affected days), restores rollups via `PartitionRebuild`, applies
       `traces` retention to `otel_trace_summaries`, and drops the swapped-out
       legacy staging tables.
  """

  alias ServiceRadar.Analytics.StarRocks.Env
  alias ServiceRadar.Analytics.StarRocks.MySQL
  alias ServiceRadar.Analytics.StarRocks.PartitionRebuild
  alias ServiceRadar.Analytics.StarRocks.Retention
  alias ServiceRadar.Analytics.StarRocks.Schema
  alias ServiceRadar.Analytics.StarRocks.SchemaMigrator
  alias ServiceRadar.Analytics.StarRocks.TraceLayout
  alias ServiceRadar.Analytics.StarRocks.TraceSummaries
  alias ServiceRadar.Analytics.StarRocks.TraceWriteGate
  alias ServiceRadar.Jobs.RefreshTraceSummariesWorker
  alias ServiceRadar.Repo.DirectSession

  require Logger

  @conn __MODULE__.Conn
  # Distinct from SchemaMigrator (7_203_950_114) and RefreshTraceSummariesWorker.
  @lock_key 7_203_950_115
  @lock_classid div(@lock_key, 4_294_967_296)
  @lock_objid rem(@lock_key, 4_294_967_296)
  @lock_held_sql """
  SELECT EXISTS (
    SELECT 1 FROM pg_locks
    WHERE locktype = 'advisory' AND granted AND pid = pg_backend_pid()
      AND classid::bigint = $1 AND objid::bigint = $2 AND objsubid = 1
  )
  """
  @lock_timeout_ms 10_000
  @ddl_timeout_ms 14_400_000
  @scan_timeout_s 14_400
  @max_replication 3

  @spans "otel_traces"
  @summaries "otel_trace_summaries"
  @spans_staging "otel_traces__migrate"
  @summaries_staging "otel_trace_summaries__migrate"
  @trace_rollups ["traces_stats_5m", "spans_red_1h"]
  @spans_keys ["trace_id", "span_id", "timestamp"]
  @spans_partitioned_sort_key ["timestamp", "trace_id"]
  @summaries_partitioned_primary_key ["trace_id", "day"]

  @future_slack_days 1
  @progress_every 24
  @catch_up_clock_overlap_seconds 300
  @watermark_settle_overlap_seconds 30

  @default_throttle_ms 250
  @default_catch_up_threshold 500
  @default_max_catch_up_passes 10
  @default_pause_bound_ms 15_000
  @default_pause_safety_margin_ms 2_000
  @default_drain_timeout_ms 5_000
  @default_summary_lock_wait_ms 30_000
  @rpc_timeout_ms 5_000

  @type outcome :: :already_partitioned | :migrated

  @doc """
  Runs or resumes the online migration of StarRocks trace tables to the
  partitioned layout.

  Returns:
    * `{:ok, :already_partitioned}` when both canonical trace tables are
      already partitioned and no `__migrate` staging tables remain.
    * `{:ok, :migrated}` when the migration (or interrupted recovery) finishes.
    * `{:error, :migration_in_progress}` when another node holds the migration
      advisory lock.
    * `{:error, :pause_bound_exceeded}` when draining or final catch-up could
      not finish inside `:pause_bound_ms` (legacy tables remain untouched and
      writers are resumed before returning).
    * `{:error, reason}` on warehouse or lock failures.
  """
  @spec run(keyword()) :: {:ok, outcome()} | {:error, term()}
  def run(opts \\ []) when is_list(opts) do
    database = Keyword.get_lazy(opts, :database, fn -> Env.config()[:database] end)

    if Schema.valid_database?(database) do
      with_query(opts, fn query ->
        with {:ok, replication_num} <- replication_num(query, opts) do
          state = build_state(query, database, replication_num, opts)
          try_lock = Keyword.get(opts, :try_lock, &try_advisory_lock/1)

          run_locked(try_lock, state)
        end
      end)
    else
      {:error, {:invalid_database, database}}
    end
  end

  defp build_state(query, database, replication_num, opts) do
    pause_bound_ms = Keyword.get(opts, :pause_bound_ms, @default_pause_bound_ms)

    default_margin = min(@default_pause_safety_margin_ms, div(pause_bound_ms, 5))

    pause_safety_margin_ms =
      Keyword.get(opts, :pause_safety_margin_ms, default_margin)

    summary_lock_wait_ms =
      Keyword.get(opts, :summary_lock_wait_ms, @default_summary_lock_wait_ms)

    retention_days =
      Keyword.get_lazy(opts, :retention_days, fn ->
        Retention.dataset_days(:traces)
      end)

    %{
      query: query,
      database: database,
      replication_num: replication_num,
      migrations: Keyword.get_lazy(opts, :migrations, &Schema.migrations/0),
      retention_days: Retention.partitions(:traces, retention_days),
      throttle_ms: Keyword.get(opts, :throttle_ms, @default_throttle_ms),
      catch_up_threshold: Keyword.get(opts, :catch_up_threshold, @default_catch_up_threshold),
      max_catch_up_passes:
        max(Keyword.get(opts, :max_catch_up_passes, @default_max_catch_up_passes), 1),
      pause_bound_ms: pause_bound_ms,
      pause_safety_margin_ms: pause_safety_margin_ms,
      drain_timeout_ms: Keyword.get(opts, :drain_timeout_ms, @default_drain_timeout_ms),
      sleep: Keyword.get(opts, :sleep, &Process.sleep/1),
      now_fn: Keyword.get(opts, :now_fn, &DateTime.utc_now/0),
      monotonic_ms:
        Keyword.get(opts, :monotonic_ms, fn -> System.monotonic_time(:millisecond) end),
      with_summary_lock:
        Keyword.get(opts, :with_summary_lock, fn fun ->
          RefreshTraceSummariesWorker.with_refresh_lock(fun, wait_ms: summary_lock_wait_ms)
        end),
      write_gate:
        Keyword.get(opts, :write_gate, %{
          with_writer_lock: &with_writer_lock/2,
          pause_cluster: &TraceWriteGate.pause_cluster/1,
          drain_cluster: &TraceWriteGate.drain_cluster/1,
          resume_cluster: &TraceWriteGate.resume_cluster/0
        }),
      forget_layout_cluster: Keyword.get(opts, :forget_layout_cluster, &forget_layout_cluster/0),
      still_locked: fn -> :ok end
    }
  end

  defp run_locked(try_lock, state) do
    case try_lock.(fn still_locked ->
           execute(%{state | still_locked: still_locked})
         end) do
      :busy -> {:error, :migration_in_progress}
      result -> result
    end
  rescue
    exception -> {:error, exception}
  end

  defp execute(state) do
    case classify_warehouse(state) do
      {:ok, :already_partitioned, _layouts} ->
        {:ok, :already_partitioned}

      {:ok, :post_swap_cleanup, layouts} ->
        Logger.info("Resuming StarRocks trace table online migration: post-swap cleanup")
        post_swap_cleanup(state, spans_staging?: Map.get(layouts, @spans_staging) == :legacy)

      {:ok, :finish_swap, layouts} ->
        Logger.info("Resuming StarRocks trace table online migration: completing summary swap")
        finish_swap(state, Map.get(layouts, @spans_staging) == :legacy)

      {:ok, :migrate, _layouts} ->
        Logger.info(
          "Starting StarRocks trace table online migration (#{state.retention_days} days kept)"
        )

        migrate(state)

      {:error, reason} ->
        {:error, reason}
    end
  end

  # -- Phase classification ---------------------------------------------------

  defp classify_warehouse(state) do
    sql =
      "SELECT TABLE_NAME, PARTITION_KEY, SORT_KEY, PRIMARY_KEY " <>
        "FROM information_schema.tables_config " <>
        "WHERE TABLE_SCHEMA = '#{state.database}' " <>
        "AND TABLE_NAME IN ('#{@spans}', '#{@summaries}', '#{@spans_staging}', '#{@summaries_staging}')"

    with {:ok, %{rows: rows}} <- query(state, sql) do
      layouts =
        Map.new(rows, fn [table, partition_key, sort_key, primary_key | _] ->
          name = to_string(table)
          {name, table_layout(name, partition_key, sort_key, primary_key)}
        end)

      case classify_layouts(
             Map.get(layouts, @spans),
             Map.get(layouts, @summaries),
             Map.get(layouts, @spans_staging),
             Map.get(layouts, @summaries_staging)
           ) do
        {:ok, phase} -> {:ok, phase, layouts}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp table_layout(name, partition_key, sort_key, _primary_key)
       when name in [@spans, @spans_staging] do
    if not blank?(partition_key) and key_columns(sort_key) == @spans_partitioned_sort_key,
      do: :partitioned,
      else: :legacy
  end

  defp table_layout(name, partition_key, _sort_key, primary_key)
       when name in [@summaries, @summaries_staging] do
    if not blank?(partition_key) and
         key_columns(primary_key) == @summaries_partitioned_primary_key,
       do: :partitioned,
       else: :legacy
  end

  defp classify_layouts(:partitioned, :partitioned, nil, nil), do: {:ok, :already_partitioned}

  defp classify_layouts(:partitioned, :partitioned, _spans_st, _sum_st),
    do: {:ok, :post_swap_cleanup}

  defp classify_layouts(:partitioned, :legacy, _spans_st, :partitioned), do: {:ok, :finish_swap}

  defp classify_layouts(:legacy, :legacy, spans_st, sum_st)
       when spans_st in [nil, :partitioned] and sum_st in [nil, :partitioned], do: {:ok, :migrate}

  defp classify_layouts(nil, _summaries, _spans_st, _sum_st), do: {:error, :no_trace_tables}
  defp classify_layouts(_spans, nil, _spans_st, _sum_st), do: {:error, :no_trace_tables}

  defp classify_layouts(spans, summaries, spans_st, sum_st),
    do: {:error, {:unexpected_layout, {spans, summaries, spans_st, sum_st}}}

  # -- Full migration path ----------------------------------------------------

  defp migrate(state) do
    with :ok <- ensure_staging_tables(state),
         {:ok, columns} <- shared_columns(state, @spans, @spans_staging),
         :ok <- backfill_spans(state, columns),
         :ok <- derive_all_summaries(state, @spans_staging, @summaries_staging),
         {:ok, anchor} <- pre_cutover_catch_up(state, columns),
         :ok <- cutover(state, columns, anchor) do
      post_swap_cleanup(state, spans_staging?: true, columns: columns, anchor: anchor)
    end
  end

  defp ensure_staging_tables(state) do
    with {:ok, spans_sql} <- staging_create_sql(state, @spans, @spans_staging),
         {:ok, summaries_sql} <- staging_create_sql(state, @summaries, @summaries_staging),
         :ok <- exec(state, spans_sql) do
      exec(state, summaries_sql)
    end
  end

  defp staging_create_sql(state, table, staging) do
    pattern = ~r/^CREATE\s+TABLE\s+IF\s+NOT\s+EXISTS\s+\S+\.#{table}\s*\(/i

    statement =
      state.migrations
      |> Enum.flat_map(& &1.statements)
      |> Enum.filter(&Regex.match?(pattern, &1))
      |> List.last()

    case statement do
      nil ->
        {:error, {:missing_shipped_definition, table}}

      sql ->
        rewritten =
          sql
          |> Schema.retarget(state.database, state.replication_num)
          |> String.replace(
            ~r/(CREATE\s+TABLE\s+IF\s+NOT\s+EXISTS\s+\S+\.)#{table}\b/i,
            "\\1#{staging}",
            global: false
          )
          |> String.replace(
            ~r/"partition_live_number"\s*=\s*"\d+"/,
            ~s("partition_live_number" = "#{state.retention_days}")
          )

        {:ok, rewritten}
    end
  end

  defp backfill_spans(state, columns) do
    with {:ok, wanted} <- hours_in(state, @spans, "timestamp", state.retention_days),
         {:ok, done} <- hours_in(state, @spans_staging, "timestamp", state.retention_days) do
      pending = wanted -- done
      copy_hours(state, columns, pending)
    end
  end

  defp copy_hours(_state, _columns, []), do: :ok

  defp copy_hours(state, columns, hours) do
    total = length(hours)
    Logger.info("StarRocks trace migration backfill: #{total} hours to copy")

    hours
    |> Enum.with_index(1)
    |> Enum.reduce_while(:ok, fn {hour, index}, :ok ->
      case exec(state, copy_hour_sql(state, columns, hour)) do
        :ok ->
          if rem(index, @progress_every) == 0 and index < total do
            Logger.info(
              "StarRocks trace migration backfill: #{total - index} of #{total} hours left"
            )
          end

          if state.throttle_ms > 0 and index < total do
            state.sleep.(state.throttle_ms)
          end

          {:cont, :ok}

        {:error, reason} ->
          {:halt, {:error, {:backfill, hour, reason}}}
      end
    end)
  end

  defp derive_all_summaries(state, spans_table, summaries_table) do
    with {:ok, hours} <- hours_in(state, spans_table, "timestamp", state.retention_days) do
      days = hours |> Enum.map(&date_of!/1) |> Enum.uniq() |> Enum.sort(Date)
      derive_days(state, days, spans_table, summaries_table)
    end
  end

  defp derive_days(_state, [], _spans_table, _summaries_table), do: :ok

  defp derive_days(state, days, spans_table, summaries_table) do
    now = state.now_fn.()
    q_spans = qualified(state, spans_table)
    q_summaries = qualified(state, summaries_table)

    Enum.reduce_while(days, :ok, fn date, :ok ->
      opts = [
        query: &query(state, &1),
        spans_table: q_spans,
        summaries_table: q_summaries,
        now: now
      ]

      case TraceSummaries.derive_day(date, state.retention_days, opts) do
        {:ok, _written} -> {:cont, :ok}
        {:error, :pause_bound_exceeded} -> {:halt, {:error, :pause_bound_exceeded}}
        {:error, reason} -> {:halt, {:error, {:derive_day, date, reason}}}
      end
    end)
  end

  # -- Pre-cutover catch-up ---------------------------------------------------

  defp pre_cutover_catch_up(state, columns) do
    do_pre_cutover_catch_up(state, columns, 1, nil)
  end

  defp do_pre_cutover_catch_up(state, columns, pass, prev_anchor) do
    pass_started_at = state.now_fn.()

    hours_result =
      if pass == 1 do
        hours_in(state, @spans, "timestamp", state.retention_days)
      else
        since = DateTime.shift(prev_anchor, second: -@catch_up_clock_overlap_seconds)
        hours_modified_since(state, @spans, since)
      end

    with {:ok, hours} <- hours_result,
         {:ok, %{copied: copied, affected_days: days}} <-
           catch_up_hours(state, @spans, @spans_staging, columns, hours),
         :ok <- derive_days(state, days, @spans_staging, @summaries_staging) do
      cond do
        copied <= state.catch_up_threshold ->
          {:ok, pass_started_at}

        pass < state.max_catch_up_passes ->
          Logger.info(
            "StarRocks trace migration catch-up pass #{pass} copied #{copied} spans " <>
              "(threshold #{state.catch_up_threshold}); running another pass"
          )

          do_pre_cutover_catch_up(state, columns, pass + 1, pass_started_at)

        true ->
          {:error, {:catch_up_not_converged, copied}}
      end
    end
  end

  defp catch_up_hours(state, from_table, to_table, columns, hours) do
    hours
    |> Enum.reduce_while({:ok, %{copied: 0, affected_days: MapSet.new()}}, fn hour, {:ok, acc} ->
      case query(state, catch_up_hour_sql(state, from_table, to_table, columns, hour)) do
        {:ok, %{num_rows: count}} when is_integer(count) and count > 0 ->
          {:cont,
           {:ok,
            %{
              copied: acc.copied + count,
              affected_days: MapSet.put(acc.affected_days, date_of!(hour))
            }}}

        {:ok, %{num_rows: 0}} ->
          {:cont, {:ok, acc}}

        {:ok, _result} ->
          # Driver/fake omitted num_rows; conservatively mark the day affected.
          {:cont, {:ok, %{acc | affected_days: MapSet.put(acc.affected_days, date_of!(hour))}}}

        {:error, :pause_bound_exceeded} ->
          {:halt, {:error, :pause_bound_exceeded}}

        {:error, reason} ->
          {:halt, {:error, {:catch_up, hour, reason}}}
      end
    end)
    |> case do
      {:ok, %{copied: copied, affected_days: days}} ->
        {:ok, %{copied: copied, affected_days: days |> MapSet.to_list() |> Enum.sort(Date)}}

      error ->
        error
    end
  end

  # -- Bounded-pause cutover --------------------------------------------------

  defp cutover(state, columns, anchor) do
    case state.with_summary_lock.(fn set_watermark ->
           run_paused_cutover(state, columns, anchor, set_watermark)
         end) do
      {:ok, :swapped} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp run_paused_cutover(state, columns, anchor, set_watermark) do
    pause_started = state.monotonic_ms.()
    pause_deadline = pause_started + state.pause_bound_ms

    with_paused_writers(state, fn ->
      with :ok <- drain_within_budget(state, pause_deadline),
           {:ok, :migrate} <- recheck_layout_for_swap(state, :migrate),
           :ok <- final_catch_up(state, columns, anchor, pause_deadline),
           :ok <- ensure_swap_budget(state, pause_deadline),
           :ok <- drop_views_and_swap(state, pause_deadline),
           :ok <- align_post_swap_state(state, set_watermark) do
        {:ok, :swapped}
      end
    end)
  end

  defp drop_views_and_swap(state, pause_deadline) do
    case drop_views_and_swap_spans(state, pause_deadline) do
      :ok ->
        exec(state, swap_sql(state, @summaries, @summaries_staging))

      {:error, reason} ->
        restore_views_best_effort(state)
        {:error, reason}
    end
  end

  defp drop_views_and_swap_spans(state, pause_deadline) do
    bounded_view_state = state |> with_pause_deadline(pause_deadline) |> view_state()

    with :ok <- PartitionRebuild.drop_views(bounded_view_state, @trace_rollups),
         :ok <- ensure_swap_budget(state, pause_deadline) do
      exec(state, swap_sql(state, @spans, @spans_staging))
    end
  rescue
    exception ->
      restore_views_best_effort(state)
      reraise exception, __STACKTRACE__
  end

  defp restore_views_best_effort(state) do
    case PartitionRebuild.restore_views(view_state(state), @trace_rollups) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("Failed to restore trace rollups after aborted swap: #{inspect(reason)}")
        :ok
    end
  rescue
    exception ->
      Logger.warning(
        "Failed to restore trace rollups after aborted swap: #{Exception.message(exception)}"
      )

      :ok
  end

  defp final_catch_up(state, columns, anchor, pause_deadline) do
    bounded_state = with_pause_deadline(state, pause_deadline)
    since = DateTime.shift(anchor, second: -@catch_up_clock_overlap_seconds)

    with {:ok, hours} <- hours_modified_since(bounded_state, @spans, since),
         {:ok, %{affected_days: days}} <-
           catch_up_hours(bounded_state, @spans, @spans_staging, columns, hours) do
      derive_days(bounded_state, days, @spans_staging, @summaries_staging)
    end
  end

  # -- Crash-between-swaps recovery (:finish_swap) ----------------------------

  # A previous run swapped `otel_traces` onto the partitioned layout and
  # stopped before swapping `otel_trace_summaries`. New spans written after
  # the previous pause expired landed directly in partitioned `otel_traces`, so
  # derive summaries from `otel_traces` into `otel_trace_summaries__migrate`
  # before taking the bounded pause for the final gap and swap 2.
  defp finish_swap(state, spans_staging?) do
    pre_sync_at = state.now_fn.()

    with :ok <- derive_all_summaries(state, @spans, @summaries_staging),
         :ok <- finish_swap_cutover(state, pre_sync_at) do
      post_swap_cleanup(state, spans_staging?: spans_staging?)
    end
  end

  defp finish_swap_cutover(state, anchor) do
    case state.with_summary_lock.(fn set_watermark ->
           run_finish_swap_paused(state, anchor, set_watermark)
         end) do
      {:ok, :swapped} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp run_finish_swap_paused(state, anchor, set_watermark) do
    pause_started = state.monotonic_ms.()
    pause_deadline = pause_started + state.pause_bound_ms

    with_paused_writers(state, fn ->
      bounded_state = with_pause_deadline(state, pause_deadline)
      since = DateTime.shift(anchor, second: -@catch_up_clock_overlap_seconds)

      with :ok <- drain_within_budget(state, pause_deadline),
           {:ok, :finish_swap} <- recheck_layout_for_swap(state, :finish_swap),
           {:ok, hours} <- hours_modified_since(bounded_state, @spans, since),
           days = hours |> Enum.map(&date_of!/1) |> Enum.uniq() |> Enum.sort(Date),
           :ok <- derive_days(bounded_state, days, @spans, @summaries_staging),
           :ok <- ensure_swap_budget(state, pause_deadline),
           :ok <- exec(state, swap_sql(state, @summaries, @summaries_staging)),
           :ok <- align_post_swap_state(state, set_watermark) do
        {:ok, :swapped}
      end
    end)
  end

  # -- Post-swap finish & cleanup ---------------------------------------------

  defp align_post_swap_state(state, set_watermark) do
    _ = state.forget_layout_cluster.()
    watermark = DateTime.shift(state.now_fn.(), second: -@watermark_settle_overlap_seconds)

    case set_watermark.(watermark) do
      {:ok, _written} -> :ok
      {:error, reason} -> {:error, {:watermark_align, reason}}
    end
  end

  defp post_swap_cleanup(state, opts) do
    _ = state.forget_layout_cluster.()

    with :ok <- post_swap_catch_up(state, opts),
         :ok <- PartitionRebuild.restore_views(view_state(state), @trace_rollups),
         :ok <- apply_summaries_retention(state),
         :ok <- exec(state, "DROP TABLE IF EXISTS #{qualified(state, @spans_staging)} FORCE"),
         :ok <- exec(state, "DROP TABLE IF EXISTS #{qualified(state, @summaries_staging)} FORCE") do
      Logger.info("StarRocks trace tables migrated to partitioned layout")
      {:ok, :migrated}
    end
  end

  defp post_swap_catch_up(state, opts) do
    if Keyword.get(opts, :spans_staging?, false) do
      columns_result =
        case Keyword.fetch(opts, :columns) do
          {:ok, columns} -> {:ok, columns}
          :error -> shared_columns(state, @spans_staging, @spans)
        end

      hours_result =
        case Keyword.get(opts, :anchor) do
          %DateTime{} = anchor ->
            since = DateTime.shift(anchor, second: -@catch_up_clock_overlap_seconds)
            hours_modified_since(state, @spans_staging, since)

          nil ->
            hours_in(state, @spans_staging, "timestamp", state.retention_days)
        end

      with {:ok, columns} <- columns_result,
           {:ok, hours} <- hours_result,
           {:ok, %{affected_days: days}} <-
             catch_up_hours(state, @spans_staging, @spans, columns, hours) do
        derive_days(state, days, @spans, @summaries)
      end
    else
      :ok
    end
  end

  defp apply_summaries_retention(state) do
    exec(
      state,
      "ALTER TABLE #{qualified(state, @summaries)} SET (\"partition_live_number\" = \"#{state.retention_days}\")"
    )
  end

  # -- Budget & layout guards -------------------------------------------------

  defp with_paused_writers(state, fun) do
    with :ok <- state.write_gate.pause_cluster.(state.pause_bound_ms) do
      try do
        case state.write_gate do
          %{with_writer_lock: lock} ->
            lock.(min(state.pause_bound_ms, state.drain_timeout_ms), fun)

          _ ->
            fun.()
        end
      after
        _ = state.write_gate.resume_cluster.()
      end
    end
  end

  defp with_writer_lock(budget, fun) do
    DirectSession.run(fn session ->
      case Postgrex.transaction(
             session,
             fn tx ->
               Postgrex.query!(tx, "SET LOCAL lock_timeout = '#{max(1, budget)}ms'", [])

               case Postgrex.query(tx, "SELECT pg_advisory_xact_lock($1)", [7_203_950_116],
                      timeout: budget + @lock_timeout_ms
                    ) do
                 {:ok, _} -> fun.()
                 {:error, _} -> Postgrex.rollback(tx, :pause_bound_exceeded)
               end
             end,
             timeout: :infinity
           ) do
        {:ok, result} -> result
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  defp drain_within_budget(state, pause_deadline) do
    remaining = pause_deadline - state.monotonic_ms.() - state.pause_safety_margin_ms

    if remaining <= 0 do
      {:error, :pause_bound_exceeded}
    else
      budget = min(state.drain_timeout_ms, remaining)

      case state.write_gate.drain_cluster.(budget) do
        :ok -> :ok
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp ensure_swap_budget(state, pause_deadline) do
    remaining = pause_deadline - state.monotonic_ms.()

    if remaining >= state.pause_safety_margin_ms,
      do: :ok,
      else: {:error, :pause_bound_exceeded}
  end

  defp with_pause_deadline(state, pause_deadline) do
    base_query = state.query

    %{
      state
      | query: fn sql ->
          if state.monotonic_ms.() + state.pause_safety_margin_ms > pause_deadline do
            {:error, :pause_bound_exceeded}
          else
            base_query.(sql)
          end
        end
    }
  end

  defp recheck_layout_for_swap(state, expected) do
    case classify_warehouse(state) do
      {:ok, ^expected, _layouts} -> {:ok, expected}
      {:ok, other, _layouts} -> {:error, {:unexpected_layout_before_swap, other}}
      {:error, reason} -> {:error, reason}
    end
  end

  # -- SQL builders & warehouse queries ---------------------------------------

  defp copy_hour_sql(state, columns, hour) do
    list = column_list(columns)

    "INSERT INTO #{qualified(state, @spans_staging)} (#{list}) " <>
      "SELECT #{list} FROM #{qualified(state, @spans)} " <>
      "WHERE #{in_hour("`timestamp`", hour)}"
  end

  defp catch_up_hour_sql(state, from_table, to_table, columns, hour) do
    on = Enum.map_join(@spans_keys, " AND ", &"o.`#{&1}` = n.`#{&1}`")

    "INSERT INTO #{qualified(state, to_table)} (#{column_list(columns)}) " <>
      "SELECT #{column_list(columns, "o.")} FROM #{qualified(state, from_table)} o " <>
      "LEFT ANTI JOIN #{qualified(state, to_table)} n " <>
      "ON #{on} AND #{in_hour("n.`timestamp`", hour)} " <>
      "WHERE #{in_hour("o.`timestamp`", hour)}"
  end

  defp swap_sql(state, table, staging) do
    "ALTER TABLE #{qualified(state, table)} SWAP WITH #{staging}"
  end

  defp in_hour(column, hour) do
    "#{column} >= '#{hour}' AND #{column} < DATE_ADD('#{hour}', INTERVAL 1 HOUR)"
  end

  defp hours_in(state, table, time_column, days) do
    column = "`#{time_column}`"

    @future_slack_days..-days//-1
    |> Enum.reduce_while({:ok, []}, fn day, {:ok, found} ->
      sql =
        "SELECT /*+ SET_VAR(query_timeout = #{@scan_timeout_s}) */ DISTINCT " <>
          "date_trunc('hour', #{column}) FROM #{qualified(state, table)} " <>
          "WHERE #{column} >= #{day_start(day)} AND #{column} < #{day_start(day + 1)} " <>
          "AND #{retention_window(column, days)} ORDER BY 1 DESC"

      case query(state, sql) do
        {:ok, %{rows: rows}} ->
          hours = Enum.map(rows, fn [hour | _] -> hour |> to_string() |> String.slice(0, 19) end)
          {:cont, {:ok, [hours | found]}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, found} -> {:ok, found |> Enum.reverse() |> Enum.concat()}
      error -> error
    end
  end

  defp hours_modified_since(state, table, %DateTime{} = since) do
    sql =
      "SELECT DISTINCT date_trunc('hour', `timestamp`) FROM #{qualified(state, table)} " <>
        "WHERE (created_at >= #{literal(since)} OR created_at IS NULL) " <>
        "AND #{retention_window("`timestamp`", state.retention_days)} ORDER BY 1 DESC"

    case query(state, sql) do
      {:ok, %{rows: rows}} ->
        {:ok, Enum.map(rows, fn [hour | _] -> hour |> to_string() |> String.slice(0, 19) end)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp day_start(0), do: "date_trunc('day', UTC_TIMESTAMP())"

  defp day_start(offset) when offset > 0,
    do: "DATE_ADD(date_trunc('day', UTC_TIMESTAMP()), INTERVAL #{offset} DAY)"

  defp day_start(offset),
    do: "DATE_SUB(date_trunc('day', UTC_TIMESTAMP()), INTERVAL #{-offset} DAY)"

  defp retention_window(column, days) do
    "#{column} >= DATE_SUB(UTC_TIMESTAMP(), INTERVAL #{days} DAY) " <>
      "AND #{column} < DATE_ADD(UTC_TIMESTAMP(), INTERVAL #{@future_slack_days} DAY)"
  end

  defp shared_columns(state, from, to) do
    with {:ok, from_columns} <- columns(state, from),
         {:ok, to_columns} <- columns(state, to) do
      case Enum.filter(from_columns, &(&1 in to_columns)) do
        [] -> {:error, {:no_shared_columns, from, to}}
        shared -> {:ok, shared}
      end
    end
  end

  defp columns(state, table) do
    sql =
      "SELECT COLUMN_NAME FROM information_schema.columns " <>
        "WHERE table_schema = '#{state.database}' AND table_name = '#{table}' " <>
        "ORDER BY ORDINAL_POSITION"

    case query(state, sql) do
      {:ok, %{rows: rows}} -> {:ok, Enum.map(rows, fn [col | _] -> to_string(col) end)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp column_list(columns, prefix \\ ""), do: Enum.map_join(columns, ", ", &"#{prefix}`#{&1}`")

  defp date_of!(hour) do
    hour |> String.slice(0, 10) |> Date.from_iso8601!()
  end

  defp literal(%DateTime{} = instant) do
    naive = instant |> DateTime.shift_zone!("Etc/UTC") |> DateTime.to_naive()
    {micros, _precision} = naive.microsecond
    fraction = micros |> Integer.to_string() |> String.pad_leading(6, "0")
    "'" <> Calendar.strftime(naive, "%Y-%m-%d %H:%M:%S") <> "." <> fraction <> "'"
  end

  defp key_columns(value) do
    value
    |> to_string()
    |> String.split(",")
    |> Enum.map(&(&1 |> String.trim() |> String.trim("`") |> String.downcase()))
    |> Enum.reject(&(&1 == ""))
  end

  defp blank?(nil), do: true
  defp blank?(value), do: value |> to_string() |> String.trim() == ""

  defp qualified(state, table), do: "#{state.database}.#{table}"

  defp view_state(state) do
    Map.take(state, [:query, :database, :replication_num, :migrations, :still_locked])
  end

  defp query(state, sql) do
    state.still_locked.()
    state.query.(sql)
  end

  defp exec(state, sql) do
    case query(state, sql) do
      {:ok, _result} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # -- Connection, replication, lock, and cluster helpers ---------------------

  defp with_query(opts, fun) do
    case Keyword.fetch(opts, :query) do
      {:ok, query} ->
        fun.(query)

      :error ->
        conn_opts =
          Env.config()
          |> SchemaMigrator.connection_opts()
          |> Keyword.put(:name, @conn)

        case MyXQL.start_link(conn_opts) do
          {:ok, pid} ->
            try do
              fun.(&MySQL.query(&1, conn: @conn, timeout: @ddl_timeout_ms))
            after
              GenServer.stop(pid)
            end

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  defp replication_num(query, opts) do
    case Keyword.fetch(opts, :replication_num) do
      {:ok, count} when is_integer(count) and count > 0 -> {:ok, count}
      :error -> detect_replication_num(query)
    end
  end

  defp detect_replication_num(query) do
    backends = alive_nodes(query, "SHOW BACKENDS")
    compute_nodes = alive_nodes(query, "SHOW COMPUTE NODES")

    cond do
      backends > 0 -> {:ok, min(backends, @max_replication)}
      compute_nodes > 0 -> {:ok, @max_replication}
      true -> {:error, :no_live_starrocks_node}
    end
  end

  defp alive_nodes(query, sql) do
    with {:ok, %{columns: columns, rows: rows}} <- query.(sql),
         index when is_integer(index) <- Enum.find_index(columns, &(&1 == "Alive")) do
      Enum.count(rows, &(&1 |> Enum.at(index) |> to_string() |> String.downcase() == "true"))
    else
      _ -> 0
    end
  end

  defp try_advisory_lock(fun) do
    DirectSession.run(fn session ->
      case Postgrex.query!(session, "SELECT pg_try_advisory_lock($1)", [@lock_key],
             timeout: @lock_timeout_ms
           ) do
        %{rows: [[true]]} ->
          try do
            fun.(fn -> ensure_lock_held!(session) end)
          after
            release_advisory_lock(session)
          end

        %{rows: [[false]]} ->
          :busy
      end
    end)
  end

  defp ensure_lock_held!(session) do
    case Postgrex.query!(session, @lock_held_sql, [@lock_classid, @lock_objid],
           timeout: @lock_timeout_ms
         ) do
      %{rows: [[true]]} -> :ok
      _ -> raise "lost StarRocks trace migration advisory lock"
    end
  end

  defp release_advisory_lock(session) do
    try do
      Postgrex.query(session, "SELECT pg_advisory_unlock($1)", [@lock_key],
        timeout: @lock_timeout_ms
      )
    rescue
      _ -> :ok
    catch
      _, _ -> :ok
    end

    :ok
  end

  defp forget_layout_cluster do
    nodes = [node() | Node.list()]
    results = :erpc.multicall(nodes, TraceLayout, :forget, [], @rpc_timeout_ms)

    failures =
      nodes
      |> Enum.zip(results)
      |> Enum.reject(&match?({_node, {:ok, :ok}}, &1))

    if failures != [] do
      Logger.warning(
        "TraceLayout.forget/0 failed on some nodes (1-minute cache will expire): #{inspect(failures)}"
      )
    end

    :ok
  end
end
