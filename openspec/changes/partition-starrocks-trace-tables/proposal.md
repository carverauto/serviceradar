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

- StarRocks trace summaries move to a day-partitioned table,
  `otel_trace_summaries_by_day`, keyed `(trace_id, day)`. `day` is assigned
  once, when a trace is first summarized (the UTC date of its earliest
  visible span known then), and never changes. A summary row therefore never
  moves partition: no insert-then-delete and no duplicate window (design
  Decision 1).
- One summary builder, shared by the writer, the backfill and the catch-up,
  resolves a trace's existing `day` with a lookup bounded by a single
  late-span horizon it owns, and enforces that horizon: a span outside every
  existing row's window opens a row for its own day. Spans stamped later
  than now plus a small clock-skew allowance are deferred until the clock
  passes them, so spans from a host whose clock runs ahead appear late rather
  than wrong (design Decision 2).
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
- The trace detail link carries the row's fixed `day`. The summary lookup is
  bounded by it and takes only the row whose `(trace_id, day)` matches
  exactly; on a miss it falls back to the newest row by trace id, and the
  span query keeps a time bound even when no summary exists (design
  Decision 5).
- Warehouse retention expires summary day partitions together with
  `otel_traces` (dataset `traces`). The hourly summary `DELETE` is removed
  (design Decision 6).
- Existing warehouses re-derive their summaries from `otel_traces` into the
  partitioned table, day by day on the spans' event time; no mutable summary
  row is copied. The legacy `otel_trace_summaries` stays the authoritative
  read target until a drained final catch-up has completed and a durable
  cutover marker is written; only the marker selects the partitioned table,
  and the legacy table is dropped after it. The `otel_traces` rebuild
  explicitly owns `traces_stats_5m` and `spans_red_1h` (design Decision 7).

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
  - a dedicated summary rebuild beside it (design Decision 7)
  - `elixir/serviceradar_core/lib/serviceradar/analytics/starrocks/trace_summaries.ex`
  - `elixir/serviceradar_core/lib/serviceradar/jobs/refresh_trace_summaries_worker.ex`
  - `elixir/serviceradar_core/lib/serviceradar/analytics/starrocks/retention.ex`
  - `elixir/serviceradar_core/lib/serviceradar/observability/srql_runner.ex` and
    web-ng's SRQL client (pass the horizon once cut over)
  - `rust/srql/src/query/starrocks/traces.rs`
  - `elixir/web-ng/lib/serviceradar_web_ng_web/live/trace_live/show.ex` and the
    traces list link in `log_live/index.ex`
  - the direct StarRocks summary readers (`stats.ex`, `service_filter.ex`,
    `analytics/starrocks/readers.ex`), which take their table from the
    marker
- Upgrade cost: a one-time rebuild of `otel_traces`, a re-derivation of the
  summaries from it, and a backfill of the trace rollups. Peak storage is
  about twice the in-retention trace data.
