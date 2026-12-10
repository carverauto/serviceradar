# Design: Online Migration of StarRocks Trace Tables (Phase A, #7183)

## Context
`partition-starrocks-trace-tables` introduced the partitioned trace layout (`otel_traces` sorted by `(timestamp, trace_id)` with `trace_id` bloom filter; `otel_trace_summaries` partitioned by fixed `day` and keyed `(trace_id, day)`) for fresh warehouses while leaving existing warehouses on `:legacy`. Design Decision 8 sketched the Phase A online migration to move an existing warehouse without downtime, lost spans, or mixed-layout reader errors.

## Goals / Non-Goals
- **Goals:**
  - Move any `:legacy` StarRocks warehouse to `:partitioned` with zero lost spans and zero SRQL/`web-ng` reader errors during cutover.
  - Keep the migration completely off pod startup (`SchemaMigrator` does not run it) and resumable solely from warehouse table/partition state.
  - Reuse the Decision 2 partitioned summary builder (`TraceSummaries.build/5`) and `PartitionRebuild` rollup restoration rather than duplicating SQL.
  - Abort cleanly and leave legacy tables authoritative whenever the final catch-up cannot complete within the bounded writer pause.
- **Non-Goals:**
  - Removing `:legacy` reader/writer support (handled in a later phase after existing warehouses migrate).
  - Running automatically on every boot without operator intent (migration is explicitly triggered via Oban worker or RPC).

## Decisions

### 1. Staging tables and resumability from warehouse state
Staging tables use the fixed suffix `__migrate`: `otel_traces__migrate` and `otel_trace_summaries__migrate`. No migration-state table is needed in CNPG or StarRocks; each run inspects `information_schema.tables_config` and classifies state:
- Both canonical tables `:partitioned`, no `__migrate` siblings -> `:already_partitioned` (no-op).
- Both canonical tables `:partitioned`, `__migrate` siblings present (crash after swap 2) -> finish rollups, apply `Retention` to `otel_trace_summaries`, forget `TraceLayout` cluster-wide, drop `__migrate` tables.
- `otel_traces` `:partitioned` while `otel_trace_summaries` still `:legacy` and `otel_trace_summaries__migrate` is `:partitioned` (crash between swap 1 and swap 2) -> complete swap 2 (`otel_trace_summaries`), then run post-swap finish.
- Both canonical tables `:legacy` -> create missing `__migrate` tables from shipped 0022 DDL (with cluster `replication_num` and operator `traces` retention), resume hour-by-hour span copy (skipping hours already present in `otel_traces__migrate`), derive summaries ascending by event-time day, run catch-up passes, then execute the bounded-pause cutover.

### 2. Reusing Decision 2 summary builder (`TraceSummaries.derive_day/3`)
`TraceSummaries.build/5` already builds partitioned summaries from any span `selector` WHERE clause. Adding `:spans_table` and `:summaries_table` options (defaulting to `otel_traces` / `otel_trace_summaries`) and exposing `TraceSummaries.derive_day(date, retention_days, opts)` selects every span of event-time day `date` (`timestamp >= midnight(date) AND timestamp < midnight(date + 1)`) from `otel_traces__migrate` and writes into `otel_trace_summaries__migrate`. Processing days ascending preserves creation-order ownership identical to live writes, and re-running any day touched by catch-up spans is idempotent because existing rows retain their earlier `created_at`.

### 3. Bounded cluster-wide writer pause (`TraceWriteGate`)
During cutover (Decision 8 steps 4-5):
- `RefreshTraceSummariesWorker` is paused by calling `RefreshTraceSummariesWorker.with_refresh_lock/2`, which acquires its existing CNPG transaction-scoped advisory lock (`"trace_summaries"`) and passes a `set_watermark` callback so cutover updates the `trace_summaries` watermark atomically before releasing the lock. The migrator's own advisory lock is session-scoped via `DirectSession.run/1`, keeping `with_refresh_lock/2` in a top-level transaction.
- Warehouse `:otel_traces` span writers (`OtelTraces.store/2`) wrap `Destination.persist_warehouse(:otel_traces, rows)` in `TraceWriteGate.with_write/1`.
  - `TraceWriteGate` stores a single `:atomics` word per node for `pause_until_monotonic_ms` plus an in-flight counter (`in_flight`). Normal span batches execute two atomic ops with zero DB or network overhead.
  - Before final catch-up, the migrator calls `TraceWriteGate.pause_cluster(pause_bound_ms)` via `:erpc.multicall([node() | Node.list()], ...)` (failing closed if any connected node fails to acknowledge the pause), then waits up to `drain_timeout_ms` (within `pause_bound_ms`) for all nodes' `in_flight` counters to hit `0`.
  - Any `OtelTraces.store/2` arriving while paused returns `{:error, :trace_migration_paused}`. `EventWriter.Pipeline` classifies `:trace_migration_paused` as transient (`%TransientMessageError{}`), so EventWriter NAKs the JetStream batch with backoff and NATS JetStream retains and redelivers the spans once resumed without exhausting `max_deliver`.
  - Because `pause_until` is a bounded monotonic deadline (`pause_bound_ms`, default `15_000ms`), even a migrator crash automatically unpauses every node within seconds.
  - If draining, final catch-up, final day re-derivation, or pre-swap rollup drops exceed the remaining pause budget (leaving a safety margin before `pause_until`), the migrator aborts before any `SWAP`, restores dropped rollups best-effort, calls `TraceWriteGate.resume_cluster()`, releases the summary lock, and returns `{:error, :pause_bound_exceeded}`.

### 4. Atomic swap ordering and zero mixed-layout window
1. Drop `traces_stats_5m` and `spans_red_1h` (so swapping `otel_traces` does not leave inactive MVs).
2. `ALTER TABLE otel_traces SWAP WITH otel_traces__migrate`.
3. `ALTER TABLE otel_trace_summaries SWAP WITH otel_trace_summaries__migrate`.
Between steps 2 and 3, `TraceLayout.current/0` still evaluates to `:legacy` (it returns `:partitioned` only when both tables match). Readers remain valid against both tables (`otel_traces` has identical columns on both layouts, and `otel_trace_summaries` is still `:legacy` until step 3). Immediately after step 3, the migrator broadcasts `TraceLayout.forget/0` across `[node() | Node.list()]`, advances the `trace_summaries` watermark to the cutover span ingest timestamp (minus replay overlap), resumes `TraceWriteGate` across all nodes, and releases the summary lock.

### 5. Post-swap catch-up, rollups, retention, and cleanup
After writers resume, the migrator runs a final post-swap anti-join catch-up from the swapped-out `otel_traces__migrate` into `otel_traces` (and re-derives affected summary days) so any span that reached the legacy table before swap 1 is preserved. It then restores `traces_stats_5m` and `spans_red_1h` using the shipped `0022` / `0038` / `0040` DDL (shared with `PartitionRebuild`), applies `Retention` (`partition_live_number`) to `otel_trace_summaries`, and drops `otel_traces__migrate` and `otel_trace_summaries__migrate`. `RollupFreshness` serves reads from raw `otel_traces` until the new rollups complete their first refresh.

## Risks / Trade-offs
- **Disk headroom:** Peak warehouse storage for trace tables is ~2x in-retention trace size until legacy tables are dropped after swap.
- **Multi-node cache lag:** If a node was unreachable during `:erpc.multicall` for `TraceLayout.forget/0`, its 1-minute cache expires naturally while writers fail closed on mismatched schema (`NOT NULL` `day`/`created_at`).
- **High ingest rate during catch-up:** If ingest outpaces catch-up or exceeds `pause_bound_ms`, cutover aborts cleanly without swapping so the operator can tune throttle/catch-up bounds or run during a quieter window.
