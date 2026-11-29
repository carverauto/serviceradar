# Tasks

## 1. Baseline

- [ ] 1.1 On demo, record for cold and warm runs: traces list page 1 (rows read,
      latency, profile `IOTimeRemote`), span `MAX(timestamp)` over 1 day, span
      newest-first listing, and trace detail (summary + span lookups) latency.

## 2. Warehouse layout

- [ ] 2.1 Add `priv/starrocks/0047_partition_trace_tables.sql`: the partitioned
      `otel_trace_summaries` (`day` column, `PRIMARY KEY (trace_id, day)`,
      `PARTITION BY date_trunc('day', day)`, bloom filter on `trace_id`) and
      `otel_traces` sorted by `(timestamp, trace_id)` with a bloom filter on
      `trace_id`; every statement safe to repeat.
- [ ] 2.2 Add `day` to an existing unpartitioned summary table (`ADD COLUMN`) so
      the writer can set it before the rebuild swaps tables.
- [ ] 2.3 Extend `PartitionRebuild` so a rebuild copy fills declared derived
      columns (`day` <- `date_trunc('day', timestamp)`) and the catch-up
      anti-joins on the new key; cover with its existing test style.
- [ ] 2.4 Update `priv/starrocks/BUILD.bazel` notes for 0047.

## 3. Summary writer

- [ ] 3.1 `TraceSummaries.upsert/4` writes `day = date_trunc('day', timestamp)`.
- [ ] 3.2 When the run's candidate floor is in the previous day, delete that
      day's rows for traces whose summary moved to the current day, after the
      insert, naming one partition.
- [ ] 3.3 Remove the warehouse branch of the summary retention `DELETE` in
      `RefreshTraceSummariesWorker`; keep the CNPG branch.
- [ ] 3.4 Test: a trace whose newest span crosses midnight ends with exactly one
      summary row, in the new day.

## 4. Retention

- [ ] 4.1 Add `otel_trace_summaries` to the `traces` dataset in
      `ServiceRadar.Analytics.StarRocks.Retention`; update its moduledoc.

## 5. SRQL

- [ ] 5.1 `summary_rows_sql` and `summary_stats_sql` add the exact `day` bound
      next to the closed `timestamp` bounds when a time range is present.
- [ ] 5.2 Tests: generated SQL carries the `day` bound; parity fixtures produce
      the same rows as the CNPG builder for windows crossing midnight.
- [ ] 5.3 Confirm `span_rows_sql` needs no change (prunes on `timestamp`).

## 6. Trace detail

- [ ] 6.1 The traces list link carries the row's timestamp; `TraceLive.Show`
      bounds the summary lookup to that day and falls back to the unbounded
      lookup when absent.

## 7. Verify

- [ ] 7.1 Rebuild on demo; confirm both tables carry the new layout and the
      rollups are restored and fresh.
- [ ] 7.2 Repeat the 1.1 measurements cold and warm; page 1 must read only the
      partitions its window touches.
- [ ] 7.3 Check for duplicate summaries: no `trace_id` with more than one `day`
      outside a refresh run.
- [ ] 7.4 Confirm summary partitions expire with `otel_traces` and no summary
      `DELETE` statements appear in the warehouse audit log.
