# Change: Partition the StarRocks trace tables so the traces list reads only recent data

## Why

With StarRocks enabled, the Observability > Traces page is slow on a cold
cache. On our own demo environment the first page of
`in:otel_trace_summaries time:last_24h sort:timestamp:desc limit:20` takes
seconds when cold and tens of milliseconds warm. Almost none of the cold time
is CPU: the query profile puts it in remote object storage reads
(`IOTimeRemote`). To return 20 rows the query reads tens of thousands, about a
full day of summaries.

The layout in `priv/starrocks/0022_otel_traces.sql` causes this:

- `otel_trace_summaries` is a single **unpartitioned** primary-key table
  (`PRIMARY KEY (trace_id)`, `HASH(trace_id) BUCKETS 8`,
  `ORDER BY (timestamp)`). Summaries are upserted whenever late spans arrive,
  and compaction merges rowsets whose timestamp ranges reach up to the
  present. A newest-first page therefore opens zone maps, delete vectors and
  pages in every overlapping rowset of all 8 tablets, not only today's data.
  Once those bytes leave the compute node's data cache, each one is a remote
  read.
- `otel_traces` is partitioned by day but sorted by `(trace_id, timestamp)`.
  A time-bounded scan cannot prune within a day: a one-day `MAX(timestamp)`
  probe reads the whole day's spans and takes seconds cold, and a
  newest-first span listing (the traces pane's empty-list fallback) takes
  about as long.
- Retention of the unpartitioned summary table is an hourly
  `DELETE ... WHERE timestamp < cutoff` that takes seconds per run and
  rewrites delete vectors across the whole table.

## What Changes

- `otel_trace_summaries` is partitioned by a stored `day` column and keyed
  `(trace_id, day)`. `day` is a UTC midnight assigned once, when a row is
  created, and never changes; every span the row owns lies in its window.
  A summary row therefore never moves partition and no span counts in two
  rows; one trace can still have rows on several days when its spans fall
  outside an earlier row's window. This fixed day replaces the originally
  requested `date_trunc('day', timestamp)` key, midnight move and
  timestamp-bearing list link (design Decision 1).
- One summary builder, shared by the writer and the migration, assigns every
  span to exactly one row: among the rows whose window (its day widened by
  a single late-span horizon the writer owns) contains it, the one created
  first, or a new row. Unowned spans are given rows in successive windows in
  one write per batch. Each row's aggregates cover only its own spans, a row
  created later never takes a span an existing row owns, so rows only gain
  spans, and only rows that own a selected span are rewritten. The
  writer still selects only spans inside its existing four-hour candidate
  floor, so a span arriving later than that does not update its row, as
  today (design Decision 2).
- `otel_traces` keeps day partitions. Its sort key becomes
  `(timestamp, trace_id)` with a bloom filter index on `trace_id`, so
  time-bounded scans prune within a day and trace-id lookups stay cheap
  (design Decision 3).
- SRQL's StarRocks summary row and stats queries add the partition predicate
  `day >= date(start - horizon) AND day <= date(end)`, with the horizon passed
  in from the writer's single definition. A first page over the rolling
  24-hour window reads at most the partitions from `date(start - horizon)`
  through `date(end)`: three dates near midnight, two otherwise. Its results
  are unchanged (design Decision 4).
- On StarRocks, the trace detail link carries the row's fixed `day`. The
  summary lookup is bounded by it and takes only the row whose
  `(trace_id, day)` matches exactly; on a miss it falls back to the newest
  row by trace id. The span list shows the whole trace within a bounded
  window under the existing 1,000-span cap, as today, so for a split trace
  it can include spans counted in another row. CNPG trace detail is unchanged (design Decision 5).
- Warehouse retention expires summary day partitions together with
  `otel_traces` (dataset `traces`). The hourly summary `DELETE` is removed
  (design Decision 6). At the retention boundary a summary can expire up to
  about a day before some of its spans, which then open through the
  raw-span path.
- Existing warehouses are migrated once at upgrade by the StarRocks schema
  migrator: new tables under temporary names, spans copied, summaries
  re-derived from them in event-time order with the shared builder, names
  swapped, the trace rollups (`traces_stats_5m`, `spans_red_1h`) recreated
  and refreshed, old tables dropped. Each run inspects the schema and resumes
  from wherever an earlier run stopped. This standalone step replaces the
  originally requested rebuild through an extended `PartitionRebuild`. Writes arriving during the migration may be lost or
  summarized late, a short trace gap accepted for our demo-only StarRocks
  installations (design Decision 7).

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
  - `elixir/serviceradar_core/lib/serviceradar/analytics/starrocks/schema_migrator.ex`
    and a new 0047 migration step
  - `elixir/serviceradar_core/lib/serviceradar/analytics/starrocks/partition_rebuild.ex`
    (leaves the two trace tables to 0047)
  - `elixir/serviceradar_core/lib/serviceradar/analytics/starrocks/trace_summaries.ex`
  - `elixir/serviceradar_core/lib/serviceradar/jobs/refresh_trace_summaries_worker.ex`
  - `elixir/serviceradar_core/lib/serviceradar/analytics/starrocks/retention.ex`
  - `elixir/serviceradar_core/lib/serviceradar/observability/srql_runner.ex` and
    web-ng's SRQL client (pass the horizon)
  - `rust/srql/src/query/starrocks/traces.rs`
  - `elixir/web-ng/lib/serviceradar_web_ng_web/live/trace_live/show.ex` and the
    traces list link in `log_live/index.ex`
- Upgrade cost: a one-time copy of the in-retention spans, a re-derivation of
  the summaries from them, a backfill of the trace rollups, and a short gap in
  trace data. Peak storage is about twice the in-retention trace data.
