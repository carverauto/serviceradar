# Tasks

## 1. Baseline

- [ ] 1.1 On demo, record for cold and warm runs: traces list page 1 (rows read,
      latency, profile `IOTimeRemote`), span `MAX(timestamp)` over 1 day, span
      newest-first listing, and trace detail (summary + span lookups) latency.

## 2. Warehouse layout

- [ ] 2.1 Add `priv/starrocks/0047_partition_trace_tables.sql`: the partitioned
      `otel_trace_summaries_by_day` (`day` column, `PRIMARY KEY (trace_id, day)`,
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
      `otel_traces.timestamp` through the shared summary builder, catch-up
      passes, drain (hold the `trace_summaries` advisory lock, wait out the
      span stream-load maximum batch age plus a publish margin), final
      catch-up through the writer's held watermark, complete the marker,
      release the lock, and drop the legacy table only after the marker cache
      TTL. Exclude `otel_trace_summaries` from the generic copy path.
- [ ] 3.3 Tests, with hand-built span fixtures: re-deriving an hour twice
      yields the same rows; a span stamped before a backfilled row's first
      span and inside its window, ingested between an interruption and the
      replay, joins that row and adds no key; an interrupted run at each step
      leaves readers on the legacy table and resumes to the same end state; a
      span whose `created_at` precedes the drain but whose batch commits
      during the wait is summarized; a fresh install completes the marker on
      first boot.

## 4. Summary writer

- [ ] 4.1 Expose the candidate floor as `TraceSummaries.horizon_seconds/0`,
      documented as safe to raise and unsafe to lower while rows written
      under the larger value remain, and the clock-skew allowance as
      `TraceSummaries.clock_skew_seconds/0` beside it.
- [ ] 4.2 One summary builder for writer, backfill and catch-up: defer spans
      stamped after `now + S`, select the writer's ingested spans plus the
      deferred spans the clock has just passed, assign each selected span to
      the greatest existing row whose window `[day - H, day + 1 day + H)`
      contains it, start a new row with `day` = the date of the earliest
      remaining span otherwise, recompute aggregates over the row window, and
      emit the split telemetry event.
- [ ] 4.3 Gate on the marker through `TraceSummaries.read_target/0`: current
      upsert into `otel_trace_summaries` before it is complete, the builder
      into `otel_trace_summaries_by_day` after.
- [ ] 4.4 Remove the warehouse summary `prune` and its call in
      `RefreshTraceSummariesWorker`; keep the CNPG branch.
- [ ] 4.5 Tests: late spans within the horizon upsert in place across
      midnight and keep the first `day`; a late span stamped earlier than the
      row's first span keeps the key; a span beyond the horizon creates a
      second row with a later day; a span stamped beyond `now + S` is left out
      of the first summary and its day, then summarized once the clock passes
      it; every row written satisfies `day <= timestamp` and
      `date(timestamp - H) <= day`.

## 5. Retention

- [ ] 5.1 Add `otel_trace_summaries_by_day` to the `traces` dataset in
      `ServiceRadar.Analytics.StarRocks.Retention`; update its moduledoc.

## 6. SRQL

- [ ] 6.1 Add `TraceSummaries.srql_options/0`, which carries the horizon only
      once the marker is complete, and pass it from `SrqlRunner` and web-ng's
      SRQL client. Route the direct StarRocks summary readers through
      `read_target/0`.
- [ ] 6.2 `summary_rows_sql` and `summary_stats_sql` read
      `otel_trace_summaries_by_day` and add
      `day >= date_trunc('day', start - H) AND day <= end` when the horizon is
      present (the bound only with a time range), and read
      `otel_trace_summaries` unchanged otherwise.
- [ ] 6.3 Tests: for a worked example (window and horizon chosen by hand) the
      SQL carries the expected bound; without the horizon the SQL is
      unchanged; parity fixtures, including rows whose newest span lies past
      midnight of their day, return the same rows as the CNPG builder.
- [ ] 6.4 Confirm `span_rows_sql` needs no change (prunes on `timestamp`).

## 7. Trace detail

- [ ] 7.1 The StarRocks summary row exposes `day`; the traces list link
      carries it when present. The CNPG row shape is unchanged.
- [ ] 7.2 `TraceLive.Show` looks up the summary within
      `[day, day + 1 day + H]`, takes only the row whose `day` equals the
      link's, falls back to the newest row by trace id on a miss, and bounds
      the span query by the no-summary window when no summary is found;
      `derive_span_window/1` never yields an unbounded span query.
- [ ] 7.3 Tests: link with `day`; link with `day` where a split row of the
      same trace with a newer `timestamp` also lies in the window (the link's
      row opens); link without `day`; `day` pointing at an expired summary;
      a trace with spans but no summary.

## 8. Verify

- [ ] 8.1 Rebuild on demo; confirm both tables carry the new layout, the
      marker is complete, the legacy summary table is gone, and both trace
      rollups exist, refresh on schedule and are fresh.
- [ ] 8.2 Repeat the 1.1 measurements cold and warm; page 1 over the 24-hour
      window must read at most the partitions from `date(start - H)` through
      `date(end)` (three dates near midnight, two otherwise).
- [ ] 8.3 Confirm every summary satisfies `day <= timestamp` and
      `date(timestamp - H) <= day`, and record how many traces have more than
      one row.
- [ ] 8.4 Confirm summary partitions expire with `otel_traces` and the
      warehouse audit log shows no row-level `DELETE` of any kind against
      `otel_trace_summaries_by_day`.
