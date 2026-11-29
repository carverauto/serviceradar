defmodule ServiceRadar.Jobs.RefreshTraceSummariesWorkerTest do
  use ExUnit.Case, async: false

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

    # A warehouse that answers the builder's statements by shape: the range of
    # the selected spans, the write, then the selected spans outside that
    # range (`missed`).
    defp builder_warehouse(opts) do
      test = self()
      selected = Keyword.get(opts, :selected, 3)
      missed = Keyword.get(opts, :missed, 0)

      fn sql ->
        send(test, {:sql, sql})

        cond do
          sql =~ "FROM cand\nWHERE" ->
            {:ok, %{rows: [[missed]]}}

          sql =~ "COUNT(*) FROM cand\n" ->
            if selected == 0,
              do: {:ok, %{rows: [[nil, nil, 0]]}},
              else:
                {:ok,
                 %{
                   rows: [
                     [~N[2026-01-15 10:00:00.000000], ~N[2026-01-15 10:04:00.000000], selected]
                   ]
                 }}

          String.starts_with?(sql, "INSERT INTO") ->
            {:ok, %{num_rows: 2, rows: []}}
        end
      end
    end

    defp sent_statements do
      receive do
        {:sql, sql} -> [sql | sent_statements()]
      after
        0 -> []
      end
    end

    test "a window with no selected span writes nothing" do
      assert {:ok, 0} =
               TraceSummaries.upsert(@from, @to, 30,
                 now: @now,
                 query: builder_warehouse(selected: 0)
               )

      refute Enum.any?(sent_statements(), &String.starts_with?(&1, "INSERT"))
    end

    test "a selected span that arrived outside the range read first fails the run" do
      # The write selected a span its partition bounds did not cover, so its
      # row may be missing; the error keeps the worker's watermark in place.
      assert {:error, {:trace_summaries_bounds_missed, 1}} =
               TraceSummaries.upsert(@from, @to, 30,
                 now: @now,
                 query: builder_warehouse(missed: 1)
               )
    end

    test "SRQL receives the horizon from this one definition" do
      # SRQL's StarRocks summary queries read the horizon under this key.
      assert TraceSummaries.srql_options() == %{"trace_summary_horizon_seconds" => 14_400}
    end

    test "a probe passes a warehouse error through" do
      assert {:error, :down} =
               TraceSummaries.ingested_after?(@to, @to, query: capture({:error, :down}))

      assert {:error, :down} =
               TraceSummaries.any_ingested?(@from, @to, query: capture({:error, :down}))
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
  end
end
