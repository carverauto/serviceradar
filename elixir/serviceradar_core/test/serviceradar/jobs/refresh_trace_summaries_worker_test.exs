defmodule ServiceRadar.Jobs.RefreshTraceSummariesWorkerTest do
  use ExUnit.Case, async: false

  alias ServiceRadar.Analytics.StarRocks
  alias ServiceRadar.Analytics.StarRocks.TraceLayout
  alias ServiceRadar.Analytics.StarRocks.TraceSummaries
  alias ServiceRadar.Jobs.RefreshTraceSummariesWorker

  setup do
    original_config = Application.get_env(:serviceradar_core, RefreshTraceSummariesWorker)

    on_exit(fn ->
      if is_nil(original_config) do
        Application.delete_env(:serviceradar_core, RefreshTraceSummariesWorker)
      else
        Application.put_env(:serviceradar_core, RefreshTraceSummariesWorker, original_config)
      end
    end)
  end

  test "uses bounded ingest chunks for high-volume trace streams" do
    assert RefreshTraceSummariesWorker.ingest_chunk_seconds() == 300
  end

  test "uses production-safe query timeout defaults" do
    Application.delete_env(:serviceradar_core, RefreshTraceSummariesWorker)

    assert RefreshTraceSummariesWorker.probe_timeout_ms() == 30_000
    assert RefreshTraceSummariesWorker.upsert_timeout_ms() == 120_000
    assert RefreshTraceSummariesWorker.watermark_timeout_ms() == 30_000
    assert RefreshTraceSummariesWorker.cleanup_timeout_ms() == 60_000
  end

  test "allows query timeouts to be overridden by runtime config" do
    Application.put_env(:serviceradar_core, RefreshTraceSummariesWorker,
      probe_timeout_ms: 45_000,
      upsert_timeout_ms: 180_000,
      watermark_timeout_ms: 40_000,
      cleanup_timeout_ms: 90_000
    )

    assert RefreshTraceSummariesWorker.probe_timeout_ms() == 45_000
    assert RefreshTraceSummariesWorker.upsert_timeout_ms() == 180_000
    assert RefreshTraceSummariesWorker.watermark_timeout_ms() == 40_000
    assert RefreshTraceSummariesWorker.cleanup_timeout_ms() == 90_000
  end

  test "backs off by real attempts, not by trailing-refresh snoozes" do
    # 40 snoozes then a first real failure: Oban has raised max_attempts to 43 and attempt to 41.
    # The default backoff would clamp that to attempt 19 and wait about six days.
    after_snoozes = %Oban.Job{attempt: 41, max_attempts: 43}
    first_failure = %Oban.Job{attempt: 1, max_attempts: 3}

    # 15s padding + 2^1, plus at most 10% jitter.
    assert RefreshTraceSummariesWorker.backoff(after_snoozes) in 17..18
    assert RefreshTraceSummariesWorker.backoff(first_failure) in 17..18
  end

  describe "upsert_sql/0" do
    test "populates root namespace and environment from the root span" do
      sql = RefreshTraceSummariesWorker.upsert_sql()

      # Insert column list carries the new summary columns
      assert sql =~ "root_service_namespace, deployment_environment"

      # Root naming flows from the chosen-root CTE; namespace/environment
      # default to '' when the root span lacks them.
      assert sql =~ "COALESCE(r.service_namespace, '')"
      assert sql =~ "COALESCE(r.deployment_environment, '')"

      # Conflict update refreshes both columns
      assert sql =~ "root_service_namespace = EXCLUDED.root_service_namespace"
      assert sql =~ "deployment_environment = EXCLUDED.deployment_environment"

      # Change detection includes both columns
      assert sql =~
               "otel_trace_summaries.root_service_namespace IS DISTINCT FROM EXCLUDED.root_service_namespace"

      assert sql =~
               "otel_trace_summaries.deployment_environment IS DISTINCT FROM EXCLUDED.deployment_environment"
    end

    test "falls back to the earliest span as root for orphan traces" do
      sql = RefreshTraceSummariesWorker.upsert_sql()

      # A roots CTE picks one representative root per trace.
      assert sql =~ "roots AS ("
      assert sql =~ "DISTINCT ON (trace_id)"

      # True root spans (parent_span_id IS NULL) win; otherwise the earliest
      # span (min start_time_unix_nano) stands in so root_* is never NULL.
      assert sql =~ "(t.parent_span_id IS NULL) AS is_root"

      # Ordering prefers true roots, then the earliest span (deterministic
      # tie-break on span_id). Whitespace-insensitive to survive reindentation.
      collapsed = String.replace(sql, ~r/\s+/, " ")

      assert collapsed =~
               "ORDER BY trace_id, is_root DESC, start_time_unix_nano ASC NULLS LAST, span_id ASC"

      # Root naming columns are sourced from the chosen root, not a
      # NULL-parent-only FILTER (which left orphan traces blank).
      assert sql =~ "r.name"
      assert sql =~ "r.service_name"
      refute sql =~ "FILTER (WHERE t.parent_span_id IS NULL)"
    end

    test "scans otel_traces once via a materialized wanted-trace CTE" do
      sql = RefreshTraceSummariesWorker.upsert_sql()

      # The wanted trace ids are collected once into a MATERIALIZED CTE so the
      # otel_traces hypertable is not re-scanned by a second IN-subquery.
      assert sql =~ "wanted AS MATERIALIZED ("
      assert sql =~ "JOIN wanted w ON w.trace_id = t.trace_id"

      # Per-trace aggregates are computed once from the shared candidates CTE.
      assert sql =~ "aggregated AS ("

      # The doubled `trace_id IN (SELECT ... FROM otel_traces ...)` scan is gone.
      refute sql =~ "t.trace_id IN ("

      # A 1-day timestamp floor enables TimescaleDB chunk exclusion without
      # dropping any span the retention window would keep.
      assert sql =~ "t.timestamp >= $2 - INTERVAL '1 day'"
    end
  end

  # With StarRocks enabled the worker runs these statements against the
  # warehouse. Their meaning was checked against a StarRocks Frontend; these
  # pin the parts that decide which rows they touch.
  describe "warehouse statements" do
    @from ~U[2026-01-15 10:00:00Z]
    @to ~U[2026-01-15 10:05:00.250000Z]
    @now ~U[2026-01-15 10:05:01Z]

    defp capture(result) do
      test = self()

      fn sql ->
        send(test, {:sql, sql})
        result
      end
    end

    test "instants are UTC microsecond literals, never the Frontend's NOW()" do
      sql = TraceSummaries.upsert_sql(@from, @to, 30, @now)

      assert sql =~ "created_at > '2026-01-15 10:00:00.000000'"
      assert sql =~ "created_at <= '2026-01-15 10:05:00.250000'"
      refute sql =~ "NOW()"
      # refreshed_at is stamped with the run's instant.
      assert sql =~ "'2026-01-15 10:05:01.000000'\nFROM aggregated a"
    end

    test "spans older than four hours before the window, or outside retention, never enter a summary" do
      sql = TraceSummaries.upsert_sql(@from, @to, 30, @now)

      assert sql =~ "t.`timestamp` >= '2026-01-15 06:05:00.250000'"
      assert sql =~ "t.`timestamp` >= '2025-12-16 10:05:01.000000'"
    end

    test "the root is the true root span, else the earliest span" do
      sql = TraceSummaries.upsert_sql(@from, @to, 30, @now)

      assert sql =~
               "ORDER BY (parent_span_id IS NULL) DESC, start_time_unix_nano ASC NULLS LAST, span_id ASC"

      assert sql =~ "WHERE rn = 1"
    end

    test "probes read the window and report whether it held spans" do
      assert {:ok, true} =
               TraceSummaries.any_ingested?(@from, @to, query: capture({:ok, %{rows: [[1]]}}))

      assert_received {:sql, sql}
      assert sql =~ "LIMIT 1"
      assert sql =~ "`timestamp` >= '2026-01-15 06:05:00.250000'"

      assert {:ok, false} =
               TraceSummaries.any_ingested?(@from, @to, query: capture({:ok, %{rows: []}}))

      assert {:error, :down} =
               TraceSummaries.ingested_after?(@to, @to, query: capture({:error, :down}))
    end

    test "the trailing-refresh probe floors on the run's window end, not the watermark" do
      # A watermark far older than the window end must not loosen the floor:
      # any_ingested?/max_ingested_at, which decide whether the watermark can
      # advance, floor on `to`, so this probe has to agree with them.
      old_watermark = ~U[2026-01-10 00:00:00Z]

      assert {:ok, false} =
               TraceSummaries.ingested_after?(old_watermark, @to,
                 query: capture({:ok, %{rows: []}})
               )

      assert_received {:sql, sql}
      assert sql =~ "created_at > '2026-01-10 00:00:00.000000'"
      assert sql =~ "`timestamp` >= '2026-01-15 06:05:00.250000'"
      refute sql =~ "'2026-01-09 20:00:00.000000'"
    end

    test "the newest ingest time comes back as UTC, and an empty window as nil" do
      naive = ~N[2026-01-15 10:04:59.123456]

      assert {:ok, ~U[2026-01-15 10:04:59.123456Z]} =
               TraceSummaries.max_ingested_at(@from, @to,
                 query: capture({:ok, %{rows: [[naive]]}})
               )

      assert {:ok, ~U[2026-01-15 10:04:59.123456Z]} =
               TraceSummaries.max_ingested_at(@from, @to,
                 query: capture({:ok, %{rows: [["2026-01-15 10:04:59.123456"]]}})
               )

      assert {:ok, nil} =
               TraceSummaries.max_ingested_at(@from, @to, query: capture({:ok, %{rows: [[nil]]}}))
    end

    test "pruning deletes summaries older than the retention" do
      assert {:ok, 4} =
               TraceSummaries.prune(30,
                 now: @now,
                 query: capture({:ok, %{num_rows: 4, rows: []}})
               )

      assert_received {:sql, sql}
      assert sql =~ "DELETE FROM "
      assert sql =~ "otel_trace_summaries WHERE `timestamp` < '2025-12-16 10:05:01.000000'"
    end
  end

  # Both warehouse layouts (TraceLayout): a refresh and an expiry take the
  # path of the layout the warehouse reports, read through the injected
  # transport. The partitioned builder's row assignment is checked against
  # StarRocks in test/external/trace_table_migration_live_test.exs.
  describe "warehouse layouts" do
    # A warehouse on `layout` whose span selection is empty; every statement
    # other than the layout read is sent to the test.
    defp warehouse(layout) do
      test = self()

      {spans_sort_key, primary_key} =
        if layout == :partitioned,
          do: {"timestamp, trace_id", "trace_id, day"},
          else: {"trace_id, timestamp", "trace_id"}

      fn
        "SELECT TABLE_NAME, SORT_KEY, PRIMARY_KEY FROM information_schema.tables_config" <> _ ->
          {:ok,
           %{
             rows: [
               ["otel_traces", spans_sort_key, "trace_id, span_id, timestamp"],
               ["otel_trace_summaries", "timestamp", primary_key]
             ]
           }}

        sql ->
          send(test, {:sql, sql})
          {:ok, %{num_rows: 0, rows: []}}
      end
    end

    defp statements do
      receive do
        {:sql, sql} -> [sql | statements()]
      after
        0 -> []
      end
    end

    test "the legacy layout refreshes with upsert_sql/4 and expires by DELETE" do
      assert {:ok, 0} =
               TraceSummaries.upsert(@from, @to, 30, now: @now, query: warehouse(:legacy))

      # The legacy table's columns (staging's 0022: keyed by trace_id, no
      # `day` or `created_at`) and the staging window: spans ingested in
      # (from, to] whose timestamp is at most four hours before `to`.
      assert [insert] = statements()

      [columns] =
        Regex.run(~r/^INSERT INTO \S+\.otel_trace_summaries \(([^)]*)\)/, insert,
          capture: :all_but_first
        )

      assert columns |> String.split(",") |> Enum.map(&(&1 |> String.trim() |> String.trim("`"))) ==
               ~w(trace_id timestamp root_span_id root_span_name root_service_name
                  root_service_namespace deployment_environment root_span_kind
                  start_time_unix_nano end_time_unix_nano duration_ms status_code
                  status_message service_set span_count error_count refreshed_at)

      assert insert =~
               "created_at > '2026-01-15 10:00:00.000000' AND created_at <= '2026-01-15 10:05:00.250000'"

      assert insert =~ "`timestamp` >= '2026-01-15 06:05:00.250000'"

      assert {:ok, 0} = TraceSummaries.expire(30, now: @now, query: warehouse(:legacy))
      assert [delete] = statements()
      assert delete =~ "otel_trace_summaries WHERE `timestamp` < '2025-12-16 10:05:01.000000'"
    end

    test "the partitioned layout refreshes by day and deletes nothing" do
      assert {:ok, 0} =
               TraceSummaries.upsert(@from, @to, 30, now: @now, query: warehouse(:partitioned))

      # An empty selection stops after reading its dates: no write at all.
      assert [dates] = statements()
      refute dates =~ ~r/^\s*INSERT/i
      assert dates =~ "created_at > '2026-01-15 10:00:00.000000'"

      assert {:ok, 0} = TraceSummaries.expire(30, now: @now, query: warehouse(:partitioned))
      assert statements() == []
    end

    test "a layout that cannot be read fails the refresh and the expiry without a write" do
      test = self()

      down = fn
        "SELECT TABLE_NAME, SORT_KEY, PRIMARY_KEY FROM information_schema.tables_config" <> _ ->
          {:error, :down}

        sql ->
          send(test, {:sql, sql})
          {:ok, %{num_rows: 0, rows: []}}
      end

      assert {:error, :down} = TraceSummaries.upsert(@from, @to, 30, now: @now, query: down)
      assert {:error, :down} = TraceSummaries.expire(30, now: @now, query: down)
      refute_received {:sql, _statement}
    end

    test "a layout read under way when the node forgets is not cached" do
      starrocks = StarRocks
      previous = Application.get_env(:serviceradar_core, starrocks, [])
      test = self()

      on_exit(fn ->
        Application.put_env(:serviceradar_core, starrocks, previous)
        TraceLayout.forget()
      end)

      legacy = warehouse(:legacy)

      slow_legacy = fn sql ->
        send(test, {:reading, self()})

        receive do
          :answer -> legacy.(sql)
        end
      end

      Application.put_env(
        :serviceradar_core,
        starrocks,
        Keyword.put(previous, :mysql, slow_legacy)
      )

      TraceLayout.forget()
      reader = Task.async(fn -> TraceLayout.current() end)
      assert_receive {:reading, pid}

      # The tables are swapped and the node forgets while the old read is out.
      Application.put_env(
        :serviceradar_core,
        starrocks,
        Keyword.put(previous, :mysql, warehouse(:partitioned))
      )

      TraceLayout.forget()
      send(pid, :answer)
      assert {:ok, :legacy} = Task.await(reader)

      assert {:ok, :partitioned} = TraceLayout.current()
    end

    test "SRQL is told the horizon and the layout, and the legacy layout when it cannot be read" do
      starrocks = StarRocks
      previous = Application.get_env(:serviceradar_core, starrocks, [])

      on_exit(fn ->
        Application.put_env(:serviceradar_core, starrocks, previous)
        TraceLayout.forget()
      end)

      for {mysql, layout} <- [
            {warehouse(:partitioned), "partitioned"},
            {warehouse(:legacy), "legacy"},
            {fn _sql -> {:error, :down} end, "legacy"}
          ] do
        Application.put_env(:serviceradar_core, starrocks, Keyword.put(previous, :mysql, mysql))
        TraceLayout.forget()

        assert TraceSummaries.srql_options() == %{
                 "trace_summary_horizon_seconds" => 14_400,
                 "trace_layout" => layout
               }
      end
    end
  end

  describe "partitioned warehouse SQL optimization and catch-up bounds" do
    test "partitioned insert uses disjoint ownership intervals and single-pass min_by root selection" do
      test = self()

      query = fn
        "SELECT TABLE_NAME, SORT_KEY, PRIMARY_KEY FROM information_schema.tables_config" <> _ ->
          {:ok,
           %{
             rows: [
               ["otel_traces", "timestamp, trace_id", "trace_id, span_id, timestamp"],
               ["otel_trace_summaries", "timestamp", "trace_id, day"]
             ]
           }}

        sql ->
          send(test, {:sql, sql})

          cond do
            sql =~ "MIN(`timestamp`), MAX(`timestamp`)" ->
              {:ok,
               %{
                 rows: [
                   [~N[2026-01-15 00:00:00], ~N[2026-01-15 10:01:00], ~N[2026-01-15 10:04:00]]
                 ]
               }}

            sql =~ ~r/^\s*INSERT/i ->
              {:ok, %{num_rows: 1, rows: []}}

            true ->
              {:ok, %{rows: []}}
          end
      end

      assert {:ok, 1} =
               TraceSummaries.upsert(
                 ~U[2026-01-15 10:00:00Z],
                 ~U[2026-01-15 10:05:00Z],
                 30,
                 now: ~U[2026-01-15 10:05:01Z],
                 query: query
               )

      assert_received {:sql, _bounds_sql}
      assert_received {:sql, insert_sql}
      assert_received {:sql, _covered_sql}

      assert insert_sql =~ "LAG(day) OVER (PARTITION BY trace_id ORDER BY day ASC)"
      assert insert_sql =~ "LEAD(day) OVER (PARTITION BY trace_id ORDER BY day ASC)"
      assert insert_sql =~ "AS eff_lo"
      assert insert_sql =~ "AS eff_hi"
      assert insert_sql =~ "min_by("
      assert insert_sql =~ "named_struct("
      refute insert_sql =~ "ROW_NUMBER()"
      refute insert_sql =~ "JOIN roots "
    end

    test "clamps catch-up runs to at most one hour past the watermark" do
      watermark = ~U[2026-12-25 00:46:00Z]
      far_future = ~U[2026-12-25 15:46:00Z]
      recent = ~U[2026-12-25 00:51:00Z]

      assert RefreshTraceSummariesWorker.clamp_warehouse_run_end(watermark, far_future) ==
               ~U[2026-12-25 01:46:00Z]

      assert RefreshTraceSummariesWorker.clamp_warehouse_run_end(watermark, recent) == recent
    end

    test "bisects warehouse chunks that exceed big_query_mem_limit until they succeed" do
      start_at = ~U[2026-12-25 01:19:00Z]
      end_at = ~U[2026-12-25 01:24:00Z]

      oom =
        {:starrocks_mysql,
         "(5609) Memory of Group=sr_background exceed limit (big_query_mem_limit)"}

      assert RefreshTraceSummariesWorker.warehouse_memory_limit_error?(oom)
      refute RefreshTraceSummariesWorker.warehouse_memory_limit_error?(:timeout)

      parent = self()

      upsert_fn = fn from, to ->
        span = DateTime.diff(to, from, :second)
        send(parent, {:attempt, from, to, span})
        if span > 150, do: {:error, oom}, else: {:ok, 7}
      end

      assert {:ok, 14} =
               RefreshTraceSummariesWorker.upsert_warehouse_window(start_at, end_at, upsert_fn)

      assert_received {:attempt, ^start_at, ^end_at, 300}
      mid = ~U[2026-12-25 01:21:30.000000Z]
      assert_received {:attempt, ^start_at, ^mid, 150}
      assert_received {:attempt, ^mid, ^end_at, 150}

      short_end = ~U[2026-12-25 01:19:10Z]

      assert {:error, ^oom} =
               RefreshTraceSummariesWorker.upsert_warehouse_window(start_at, short_end, fn _, _ ->
                 {:error, oom}
               end)
    end
  end
end
