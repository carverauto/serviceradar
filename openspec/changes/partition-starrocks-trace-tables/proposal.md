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
- One summary builder, used by the writer on the partitioned layout, assigns every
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
- On the partitioned layout, SRQL's StarRocks summary row and stats queries add the partition predicate
  `day >= date(start - horizon) AND day <= date(end)`, with the horizon passed
  in from the writer's single definition. A first page over the rolling
  24-hour window reads at most the partitions from `date(start - horizon)`
  through `date(end)`: three dates near midnight, two otherwise. Its results
  are unchanged (design Decision 4).
- On the partitioned layout, the trace detail link carries the row's fixed `day`. The
  summary lookup is bounded by it and takes only the row whose
  `(trace_id, day)` matches exactly; on a miss it falls back to the newest
  row by trace id. The span list shows the whole trace within a bounded
  window under the existing 1,000-span cap, as today, so for a split trace
  it can include spans counted in another row. CNPG trace detail is unchanged (design Decision 5).
- On the partitioned layout, warehouse retention expires summary day
  partitions together with `otel_traces` (dataset `traces`) and no summary
  `DELETE` runs (design Decision 6). At the retention boundary a summary can expire up to
  about a day before some of its spans, which then open through the
  raw-span path.
- **Partitioned only where there is no trace data yet.** Schema version 0047
  creates the partitioned tables, swapped in empty with nothing copied, on a
  warehouse whose `otel_traces` and `otel_trace_summaries` hold no rows, which
  includes every new install; it takes seconds. A warehouse that already holds
  trace data is left on the existing (legacy) layout, untouched: 0047 issues
  no DDL there and is recorded at once (design Decision 7).
- **One source of truth for the layout.** `TraceLayout` reads whether a
  warehouse is `legacy` or `partitioned` from the summary table's primary key,
  cached per node for a minute. The summary writer, its expiry, retention, the
  JSON:API index and SRQL (`trace_layout` in the translate options) branch on
  it, and on `legacy` each behaves exactly as before this change.
- **Future work, not this change:** an online migration that moves a
  warehouse with data onto the partitioned layout with a throttled backfill,
  catch-up, a seconds-long writer pause covered by JetStream retention, and an
  atomic swap (design Decision 8).

## Out of scope

- The trace health banner probes (`Stats.trace_rollup_status/1`), which run
  uncached full-day scans on every page load. Fixed separately as a bug fix.
- Compute node data-cache sizing and disk placement. That is infrastructure
  and is handled outside this change.
- Moving a warehouse that already holds trace data onto the partitioned layout
  (design Decision 8, a later change).
- The CNPG backend. CNPG `otel_trace_summaries` and `otel_traces` keep their
  layout and remain a complete trace backend for installations without
  StarRocks. The CNPG SRQL builders and their row shapes do not change.

## Impact

- Affected specs: `srql`, `observability-signals`, `warehouse-retention`
- Affected code:
  - `elixir/serviceradar_core/lib/serviceradar/analytics/starrocks/schema_migrator.ex`
    and a new 0047 code step (`trace_table_migration.ex`)
  - `elixir/serviceradar_core/lib/serviceradar/analytics/starrocks/trace_layout.ex` (new)
  - `elixir/serviceradar_core/lib/serviceradar/analytics/starrocks/partition_rebuild.ex`
    (leaves a partitioned `otel_traces` alone)
  - `elixir/serviceradar_core/lib/serviceradar/observability/telemetry_index_read.ex`
  - `elixir/serviceradar_core/lib/serviceradar/analytics/starrocks/trace_summaries.ex`
  - `elixir/serviceradar_core/lib/serviceradar/jobs/refresh_trace_summaries_worker.ex`
  - `elixir/serviceradar_core/lib/serviceradar/analytics/starrocks/retention.ex`
  - `elixir/serviceradar_core/lib/serviceradar/observability/srql_runner.ex` and
    web-ng's SRQL client (pass the horizon and the layout)
  - `rust/srql/src/query/starrocks/traces.rs`
  - `elixir/web-ng/lib/serviceradar_web_ng_web/live/trace_live/show.ex` and the
    traces list link in `log_live/index.ex`
- Upgrade cost: none for a warehouse with trace data (two `LIMIT 1` reads);
  seconds for one without.
