# Change: Online migration of legacy StarRocks trace tables to the partitioned layout (#7183)

## Why
Existing self-hosted StarRocks warehouses that applied `priv/starrocks/0022_otel_traces.sql` before the partitioned trace layout shipped stay on the legacy layout (`otel_traces` sorted by `(trace_id, timestamp)` and unpartitioned `otel_trace_summaries` keyed by `trace_id` alone). Fresh warehouses already receive the partitioned layout, while existing warehouses stay correct but slower for long trace windows and still require row-level `DELETE` pruning on summaries. Implementing Decision 8 ("Phase A") of `partition-starrocks-trace-tables` moves existing warehouses onto the partitioned layout online without downtime, span loss, or reader errors.

## What Changes
- Add `ServiceRadar.Analytics.StarRocks.TraceWriteGate`, a lightweight cluster-wide pause/drain gate for warehouse `:otel_traces` writes backed by a local `:atomics` word (zero overhead on normal batches) and bounded auto-expiring deadlines, so `OtelTraces.store/2` fails closed during the seconds-long cutover while NATS JetStream retains span messages for redelivery.
- Add `TraceSummaries.derive_day/3` (parameterizing `:spans_table` and `:summaries_table` on the existing Decision 2 `TraceSummaries.build/5` builder) so online migration derives partitioned summary rows day-by-day ascending without duplicating summary SQL.
- Add `ServiceRadar.Analytics.StarRocks.TraceTableOnlineMigration`, an off-startup, PostgreSQL-advisory-locked, resumable online migrator implementing Decision 8:
  1. Creates `otel_traces__migrate` and `otel_trace_summaries__migrate` on the shipped partitioned 0022 DDL with cluster replication and operator `traces` retention.
  2. Throttled hour-by-hour span backfill within retention, plus ascending day-by-day summary derivation.
  3. Bounded hourly anti-join catch-up passes and affected-day summary re-derivation until delta drops below a small threshold.
  4. Bounded writer pause (acquiring `RefreshTraceSummariesWorker`'s advisory lock and pausing `TraceWriteGate` across cluster nodes with in-flight drain), final catch-up and affected-day summary re-derivation, and abort-and-resume if the pause bound is exceeded before swapping.
  5. Atomic table swap (`otel_traces` then `otel_trace_summaries`), cluster-wide `TraceLayout.forget/0`, watermark alignment, writer resume, rollup recreation (`traces_stats_5m`, `spans_red_1h`), retention application on `otel_trace_summaries`, and legacy table drop.
- Add `ServiceRadar.Jobs.MigrateStarRocksTraceTablesWorker` (Oban `:maintenance` queue, unique over `:incomplete`, operator-triggered via RPC/Oban) so operators can trigger and monitor the online migration cleanly without blocking pod startup.
- Add unit tests for every migration stage, resume path, pause-bound abort, and writer-gate behavior, plus live StarRocks coverage in `test/external/trace_table_migration_live_test.exs`.

## Impact
- Affected specs: `observability-signals`
- Affected code:
  - `elixir/serviceradar_core/lib/serviceradar/analytics/starrocks/trace_write_gate.ex`
  - `elixir/serviceradar_core/lib/serviceradar/analytics/starrocks/trace_table_online_migration.ex`
  - `elixir/serviceradar_core/lib/serviceradar/analytics/starrocks/trace_summaries.ex`
  - `elixir/serviceradar_core/lib/serviceradar/analytics/starrocks/partition_rebuild.ex`
  - `elixir/serviceradar_core/lib/serviceradar/event_writer/pipeline.ex`
  - `elixir/serviceradar_core/lib/serviceradar/event_writer/processors/otel_traces.ex`
  - `elixir/serviceradar_core/lib/serviceradar/jobs/migrate_starrocks_trace_tables_worker.ex`
  - `elixir/serviceradar_core/lib/serviceradar/jobs/refresh_trace_summaries_worker.ex`
  - `elixir/serviceradar_core/test/serviceradar/analytics/starrocks/`
  - `elixir/serviceradar_core/test/serviceradar/event_writer/`
  - `elixir/serviceradar_core/test/external/trace_table_migration_live_test.exs`
