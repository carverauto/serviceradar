# Tasks

## 1. Baseline

- [ ] 1.1 On demo, record for cold and warm runs: traces list page 1 (rows read,
      latency, profile `IOTimeRemote`), span `MAX(timestamp)` over 1 day, span
      newest-first listing, and trace detail (summary + span lookups) latency.

## 2. Warehouse layout

- [ ] 2.1 Add `priv/starrocks/0047_partition_trace_tables.sql`: the partitioned
      `otel_trace_summaries` (`day` column, `PRIMARY KEY (trace_id, day)`,
      `PARTITION BY date_trunc('day', day)`, bloom filter on `trace_id`),
      `otel_traces` sorted by `(timestamp, trace_id)` with a bloom filter on
      `trace_id`, and the `layout_cutovers` marker table; every statement
      safe to repeat.
- [ ] 2.2 Update `priv/starrocks/BUILD.bazel` notes for 0047.

## 3. Rebuild

- [ ] 3.1 Give `PartitionRebuild` an explicit owned-rollup list;
      `otel_traces` owns `traces_stats_5m` and `spans_red_1h`. Drop them
      before its swap, recreate them from the newest shipped definitions and
      refresh ALTERs, force a refresh, and verify freshness before the
      rebuild counts as done.
- [ ] 3.2 Add `TraceSummaryRebuild`, run by `PartitionRebuild` after its other
      tables: record the start in the marker, backfill by event-time hour of
      `otel_traces.timestamp`, pre-swap catch-up through the writer's day-form
      upsert, swap, post-swap catch-up, drop the old table, complete the
      marker. Exclude `otel_trace_summaries` from the generic copy path.
- [ ] 3.3 Tests, with hand-built span fixtures: re-deriving an hour twice
      yields the same rows; an interrupted run at each step resumes to the
      same end state; a fresh install completes the marker without a
      rebuild; a trace whose summary the backfill wrote and whose next span
      arrives during the rebuild ends with one row.

## 4. Summary writer

- [ ] 4.1 Expose the candidate floor as `TraceSummaries.horizon_seconds/0`,
      documented as safe to raise and unsafe to lower while rows written
      under the larger value remain.
- [ ] 4.2 `TraceSummaries.upsert/4` resolves each trace's eligible existing
      `day` with the bounded lookup, upserts into it, and otherwise inserts a
      new row with the day rule of design Decision 2; emits the split
      telemetry event.
- [ ] 4.3 Gate on the marker: current upsert while the live table is
      unpartitioned, `{:error, :trace_summary_cutover_pending}` while it is
      partitioned and the marker is incomplete, day form after.
- [ ] 4.4 Remove the warehouse summary `prune` and its call in
      `RefreshTraceSummariesWorker`; keep the CNPG branch.
- [ ] 4.5 Tests: late spans within the horizon upsert in place across
      midnight and keep the first `day`; a span beyond the horizon creates a
      second row with a later day; every row written satisfies
      `day <= timestamp` and `date(timestamp - H) <= day`.

## 5. Retention

- [ ] 5.1 Add `otel_trace_summaries` to the `traces` dataset in
      `ServiceRadar.Analytics.StarRocks.Retention`; update its moduledoc.

## 6. SRQL

- [ ] 6.1 Add `TraceSummaries.srql_options/0`, which carries the horizon only
      once the marker is complete, and pass it from `SrqlRunner` and web-ng's
      SRQL client.
- [ ] 6.2 `summary_rows_sql` and `summary_stats_sql` add
      `day >= date_trunc('day', start - H) AND day <= end` when a time range
      and the horizon are both present, and nothing otherwise.
- [ ] 6.3 Tests: for a worked example (window and horizon chosen by hand) the
      SQL carries the expected bound; without the horizon the SQL is
      unchanged; parity fixtures, including rows whose newest span lies past
      midnight of their day, return the same rows as the CNPG builder.
- [ ] 6.4 Confirm `span_rows_sql` needs no change (prunes on `timestamp`).

## 7. Trace detail

- [ ] 7.1 The StarRocks summary row exposes `day`; the traces list link
      carries it when present.
- [ ] 7.2 `TraceLive.Show` looks up the summary within
      `[day, day + 1 day + H]`, falls back to the unbounded lookup by trace
      id, and bounds the span query by the no-summary window when no summary
      is found; `derive_span_window/1` never yields an unbounded span query.
- [ ] 7.3 Tests: link with `day`, link without `day`, `day` pointing at a
      missing summary, and a trace with spans but no summary.

## 8. Verify

- [ ] 8.1 Rebuild on demo; confirm both tables carry the new layout, the
      marker is complete, and both trace rollups exist, refresh on schedule
      and are fresh.
- [ ] 8.2 Repeat the 1.1 measurements cold and warm; page 1 must read only
      today's partition and at most the bordering one.
- [ ] 8.3 Confirm every summary satisfies `day <= timestamp` and
      `date(timestamp - H) <= day`, and record how many traces have more than
      one row.
- [ ] 8.4 Confirm summary partitions expire with `otel_traces` and the
      warehouse audit log shows no row-level `DELETE` of any kind against
      `otel_trace_summaries`.
