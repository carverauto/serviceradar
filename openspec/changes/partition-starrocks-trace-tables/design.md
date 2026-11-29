# Design: Partition the StarRocks trace tables

## Context

Both trace tables are defined in `priv/starrocks/0022_otel_traces.sql`.
EventWriter writes spans to `otel_traces`. `RefreshTraceSummariesWorker`,
through `ServiceRadar.Analytics.StarRocks.TraceSummaries.upsert/4`, derives one
summary row per trace into `otel_trace_summaries`. A summary covers only the
spans inside a 4-hour candidate floor (`@candidate_floor_seconds 14_400`
before the run's window end). Its `timestamp` is the newest such span's. It
moves forward as late spans arrive, and it can move at most about 4 hours
past the trace's first summarized span.

0022 states the reason the summary table was left unpartitioned: "a summary's
timestamp is the newest span's and moves as late spans arrive, so a day
partition would split one trace across two rows." This design resolves that
tension rather than dropping it.

Measurements (demo environment, StarRocks shared-data, compute nodes with a
full data cache):

| Query | Rows read | Cold | Warm |
| --- | --- | --- | --- |
| summaries, 24h window, newest 20 | 38K-85K | 4.1-6.1 s (27 ms CPU) | 25-50 ms |
| spans, `MAX(timestamp)` over 1 day | 1.48M | up to 5.8 s | 30-60 ms |
| spans, 24h window, newest 20 | ~0.86M | 1.0-4.0 s | ~1 s |
| summaries, retention `DELETE` | whole table | 4.3-6.7 s | -- |

## Goals / Non-Goals

- Goal: the traces list's first page reads only the day partitions its time
  window touches. It does not read compacted rowsets spanning the whole
  retention.
- Goal: time-bounded span scans (newest-first listings, high-water probes)
  prune within a day partition.
- Goal: trace detail stays fast: a summary lookup and a span lookup by
  `trace_id`.
- Goal: summary retention becomes a partition drop, not a `DELETE`.
- Non-goal: changing CNPG, the SRQL row shapes, or rollup semantics.
- Non-goal: data-cache sizing or disk placement on compute nodes.

## Decisions

### Decision 1: Partition summaries on a stored `day` column; move a summary across midnight

`otel_trace_summaries` gains `day DATETIME NOT NULL`, always written as
`date_trunc('day', timestamp)`:

```
PRIMARY KEY (trace_id, day)
PARTITION BY date_trunc('day', day)
DISTRIBUTED BY HASH(trace_id) BUCKETS <right-sized per 0039>
ORDER BY (`timestamp`)
"bloom_filter_columns" = "trace_id"
```

A StarRocks primary-key table must include its partition column in the key.
Keying on `timestamp` itself would turn every late span into a new row,
because the key would change on each upsert. `day` changes only when the
newest span crosses midnight. Within a day, upserts replace the row in place,
as they do today.

When a refresh run's candidate floor reaches into the previous day (runs in
roughly the first four hours after midnight), `TraceSummaries.upsert/4` must
also remove any summary of the same traces that is left in a different day:

1. `INSERT` the run's summaries, each with its new `day`.
2. `DELETE FROM otel_trace_summaries WHERE day = <previous day> AND trace_id IN (<this run's traces whose day is the current day>)`.

Insert-then-delete means a reader may briefly see a moved trace twice, never
zero times. The window is bounded by one refresh run and affects only traces
whose newest span crossed midnight in that run. The delete names one
partition, so it does not rewrite the table the way the retention `DELETE`
did. Runs whose floor stays inside one day issue no delete.

The invariant SRQL relies on: `day = date_trunc('day', timestamp)` for every
row. The writer is the only producer of `day`, and it sets both columns
together.

Alternatives considered:

- **Partition on `date_trunc('day', timestamp)` with `timestamp` in the key.**
  Rejected: every late span would add a row instead of replacing one.
- **Partition on a stable trace start day (root or earliest span).** A trace's
  newest span can lie in the next day, so page 1 ("newest first") would have
  to scan the previous day's partition too. That bound comes from the 4-hour
  candidate floor. SRQL would then carry a copy of a worker constant, and if
  the constant changed without SRQL following, rows would silently go
  missing. The start is also not stable: a late root span replaces the
  earliest-span root and changes the start.
- **Append-only (duplicate key) summaries with read-time deduplication.**
  Rejected: every list query would pay a latest-per-trace aggregation, the
  opposite of the goal.
- **Keep the table unpartitioned and rely on compaction and cache tuning.**
  Rejected: the first page would still depend on rowsets spanning the whole
  retention staying cached, and retention would remain a whole-table
  `DELETE`.

### Decision 2: Sort spans by time within a day; look up trace ids with a bloom filter

`otel_traces` keeps `PRIMARY KEY (trace_id, span_id, timestamp)` and
`PARTITION BY date_trunc('day', timestamp)`. It changes to
`ORDER BY (timestamp, trace_id)` and adds `"bloom_filter_columns" = "trace_id"`.

Time-bounded scans (`MAX(timestamp)` high-water probes, newest-first span
listings, the rollups' per-day refresh) then prune segments and pages by zone
map within the day.

Trace detail never looks up spans without a time bound. `TraceLive.Show`
loads the summary first and derives a span window from it
(`derive_span_window/1`). So a span lookup is a partition-pruned,
hash-bucket-pruned scan of one day or two, filtered by the `trace_id` bloom
filter. The old leading-`trace_id` short key served exactly this lookup. A
narrow time window plus the bloom filter replaces it. The rebuild must be
measured before and after on trace detail (see tasks).

### Decision 3: Bound the summary lookup on trace detail

Today `in:otel_trace_summaries trace_id:"<id>" limit:1` has no time bound.
After partitioning, it would consult one tablet's bloom filter in every
retained day partition: up to 365 by default, each a potential remote read
when cold. The traces list knows each row's `timestamp`, so its link passes
it, and `TraceLive.Show` bounds the summary lookup to that row's `day`. A
link without it (shared or old URLs) keeps the unbounded lookup, which stays
correct and is only slower.

### Decision 4: Derive the `day` bound in SRQL, exactly

`summary_rows_sql` and `summary_stats_sql` in
`rust/srql/src/query/starrocks/traces.rs` add
`day >= date_trunc('day', <start>) AND day <= <end>` next to the existing
closed `timestamp` bounds whenever a time range is present. The bound follows
from the stored invariant (`day = date_trunc('day', timestamp)`), so it adds
no new constant and cannot drop a row the `timestamp` bounds keep. It exists
only to let StarRocks prune partitions. A predicate on `timestamp` alone
cannot prune a table partitioned on `day`.

Span queries need no new predicate: `otel_traces` is partitioned on an
expression of `timestamp`, which StarRocks already prunes on.

### Decision 5: Retention by partition count

`otel_trace_summaries` joins `otel_traces` under the `traces` dataset in
`ServiceRadar.Analytics.StarRocks.Retention`, so the stored retention setting
sets `partition_live_number` on both. The warehouse branch of the summary
`DELETE` in `RefreshTraceSummariesWorker` is removed. The CNPG branch and the
CNPG `DataRetentionWorker` are unchanged.

### Decision 6: Rebuild existing warehouses with PartitionRebuild

`PartitionRebuild` already moves a table onto its shipped layout when it is
not day-partitioned or its sort key differs. It copies hour by hour into
`<table>__rebuild`, swaps, runs an anti-join catch-up on the new key, and
restores the rollups. It is extended so that a table's rebuild copy may fill
columns the old table lacks from a declared expression
(`day` <- `date_trunc('day', timestamp)`). Its catch-up must likewise compare
on `(trace_id, day)`.

The new CREATE statements are shipped as `0047_partition_trace_tables.sql`.
Guarded like every other file there, it rewrites 0022's CREATEs for fresh
installs and leaves existing tables to the rebuild.

## Risks / Trade-offs

- **Transient duplicate after midnight.** A moved trace can appear twice for
  up to one refresh run. Accepted over a transient disappearance. Bounded and
  observable (see tasks: count summaries with more than one `day` per
  `trace_id`).
- **Trace detail span lookup loses its short-key index.** It is mitigated by
  the mandatory time bound and the bloom filter, and measured before rollout.
- **Rebuild cost.** One copy of the in-retention trace data plus a rollup
  backfill. On demo that is ~0.9 GB of summaries and ~0.9 GB of spans over 14
  days. Larger retentions take proportionally longer but stay hour-bounded.
- **Rollup interruption.** `traces_stats_5m` and `spans_red_1h` are absent
  between swap and restore. While they are, the RollupFreshness gate already
  routes `rollup_stats` reads to the raw table.

## Migration Plan

1. Ship 0047 and the PartitionRebuild extension. On boot, PartitionRebuild
   detects both trace tables as outdated (summaries unpartitioned, spans on
   the old sort key) and rebuilds them while readers and writers continue on
   the old tables.
2. Ship the SRQL `day` bound and the summary writer change in the same
   release. The writer writes `day` only once the swapped table has it. The
   release must sequence writer column use after the swap, or carry `day` as
   a column the old table also gains first (see Open Questions).
3. Ship the retention change. Partition count applies on the next reconcile.
4. Measure on demo with cold data: page-1 rows read and latency, span
   high-water probe rows read, trace detail latency.

## Open Questions

- Writer sequencing during the rebuild window: either (a) add `day` to the
  old unpartitioned table first (`ADD COLUMN`, already supported by the
  migrator) so the writer can always write it, or (b) gate the writer on the
  rebuild's completion. (a) is simpler and is the proposed default.
- Bucket count for the partitioned summary table under 0039's right-sizing
  rule (per-day data is about 60 MB on demo).
