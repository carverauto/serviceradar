# Change: Partition the StarRocks trace tables so the traces list reads only recent data

## Why

With StarRocks enabled, the Observability > Traces page is slow on a cold
cache. On the demo environment the first page of
`in:otel_trace_summaries time:last_24h sort:timestamp:desc limit:20` took
4.1 s and 6.1 s on cold reads. Each spent 27 ms of CPU against a 98.5%
data-cache hit ratio, and the query profile put the time in remote object
storage reads (`IOTimeRemote`). The same query takes 25-50 ms warm. To return
20 rows it read 38K-85K.

The layout in `priv/starrocks/0022_otel_traces.sql` causes this:

- `otel_trace_summaries` is a single **unpartitioned** primary-key table
  (`PRIMARY KEY (trace_id)`, `HASH(trace_id) BUCKETS 8`,
  `ORDER BY (timestamp)`). On demo it held ~8.4M rows over 14 days at
  visible version ~370K, with a compaction score of ~6. Summaries are upserted
  whenever late spans arrive, and compaction merges rowsets whose timestamp
  ranges reach up to the present. A newest-first page therefore opens zone
  maps, delete vectors and pages in every overlapping rowset of all 8
  tablets, not only today's data. Once those bytes leave the compute node's
  data cache, each one is a remote read.
- `otel_traces` is partitioned by day but sorted by `(trace_id, timestamp)`.
  A time-bounded scan cannot prune within a day.
  `SELECT MAX(timestamp) ... WHERE timestamp >= now - 1 day` read 1.48M rows
  and took up to 5.8 s cold. A newest-first span listing (the traces pane's
  empty-list fallback) took 1-4 s.
- Retention of the unpartitioned summary table is an hourly
  `DELETE ... WHERE timestamp < cutoff`, measured at 4.3-6.7 s per run. It
  rewrites delete vectors across the whole table.

## What Changes

- `otel_trace_summaries` is partitioned by day. A new stored column `day`
  always equals `date_trunc('day', timestamp)`. The primary key becomes
  `(trace_id, day)`, because a StarRocks primary-key table needs its partition
  column in the key. One row per trace is kept by moving a summary between
  partitions when its newest span crosses midnight (design Decision 1).
- `otel_traces` keeps day partitions. Its sort key becomes
  `(timestamp, trace_id)` with a bloom filter index on `trace_id`, so
  time-bounded scans prune within a day and trace-id lookups stay cheap
  (design Decision 2).
- SRQL's StarRocks summary queries add a `day` bound derived exactly from the
  time window, so the traces list's first page reads only the day partitions
  its window touches. Span queries already bound on `timestamp`, the partition
  column, and benefit from the new sort key without a query change.
- The trace detail page carries the listed row's timestamp into its summary
  lookup, so following a link from the list never probes every partition.
  A shared link without it still works.
- Warehouse retention drops summary day partitions together with
  `otel_traces` (dataset `traces`). The hourly summary `DELETE` is removed.
- Existing warehouses are moved onto the new layout by
  `ServiceRadar.Analytics.StarRocks.PartitionRebuild`, which is extended to
  fill a derived column (`day`) while copying. The trace rollups
  (`traces_stats_5m`, `spans_red_1h`) are restored and backfilled the way
  that path already restores rollups.

## Out of scope

- The trace health banner probes (`Stats.trace_rollup_status/1`), which run
  uncached full-day scans on every page load. Fixed separately as a bug fix.
- Compute node data-cache sizing and disk placement. That is infrastructure
  and is handled outside this change.
- The CNPG backend. CNPG `otel_trace_summaries` and `otel_traces` keep their
  layout and remain a complete trace backend for installations without
  StarRocks. The CNPG SRQL builders and their row shapes do not change.

## Impact

- Affected specs: `srql`, `observability-signals`, `warehouse-retention`
- Affected code:
  - `elixir/serviceradar_core/priv/starrocks/0047_partition_trace_tables.sql` (new)
  - `elixir/serviceradar_core/lib/serviceradar/analytics/starrocks/partition_rebuild.ex`
  - `elixir/serviceradar_core/lib/serviceradar/analytics/starrocks/trace_summaries.ex`
  - `elixir/serviceradar_core/lib/serviceradar/jobs/refresh_trace_summaries_worker.ex`
  - `elixir/serviceradar_core/lib/serviceradar/analytics/starrocks/retention.ex`
  - `rust/srql/src/query/starrocks/traces.rs`
  - `elixir/web-ng/lib/serviceradar_web_ng_web/live/trace_live/show.ex` and the
    traces list link in `log_live/index.ex`
- Upgrade cost: a one-time rebuild of both trace tables on existing warehouses.
  Peak storage is about twice the in-retention trace data, and the trace
  rollups are backfilled.
