# Tasks: Online Migration of StarRocks Trace Tables (Phase A, #7183)

## 1. Writer Pause Gate and Summary Day Derivation
- [x] 1.1 Add `ServiceRadar.Analytics.StarRocks.TraceWriteGate` with local `:atomics` pause deadline + in-flight counter, `with_write/1`, and cluster-wide `pause_cluster/2` / `drain_cluster/2` / `resume_cluster/1` helpers.
- [x] 1.2 Wire `OtelTraces.store/2` (warehouse path only) through `TraceWriteGate.with_write/1`, returning `{:error, :trace_migration_paused}` when paused so EventWriter leaves spans unacknowledged in JetStream for redelivery.
- [x] 1.3 Parameterize `:spans_table` and `:summaries_table` on `TraceSummaries.build/5` and expose `TraceSummaries.derive_day/3` for ascending event-time day derivation.
- [x] 1.4 Expose `RefreshTraceSummariesWorker`'s advisory lock helper and watermark update helper so the online migrator can serialize against summary refreshes and align the watermark at cutover.

## 2. Online Migration Engine and Oban Worker
- [x] 2.1 Extract or share rollup drop/restore helpers from `PartitionRebuild` so `TraceTableOnlineMigration` restores `traces_stats_5m` and `spans_red_1h` from shipped `0022` / `0038` / `0040` DDL.
- [x] 2.2 Implement `ServiceRadar.Analytics.StarRocks.TraceTableOnlineMigration` with its own PostgreSQL advisory lock, warehouse-state phase detection (`:already_partitioned`, `:finish_swap`, `:post_swap_cleanup`, `:migrate`), throttled hourly span backfill, ascending day-by-day summary derivation, bounded hourly anti-join catch-up passes, bounded writer pause + drain + final catch-up + abort-on-bound-exceeded, two-step atomic swap (`otel_traces` then `otel_trace_summaries`), cluster-wide `TraceLayout.forget/0`, watermark alignment, rollup restore, retention application, and legacy table cleanup.
- [x] 2.3 Implement `ServiceRadar.Jobs.MigrateStarRocksTraceTablesWorker` (Oban `:maintenance` queue, unique over `:incomplete`, operator-triggered via `enqueue/1` or release RPC).

## 3. Verification
- [x] 3.1 Unit tests for `TraceWriteGate` (normal path, paused fail-closed, automatic deadline expiry, in-flight drain) and `OtelTraces.store/2` paused behavior.
- [x] 3.2 Unit tests for `TraceTableOnlineMigration` covering fresh migration sequence, resume after partial backfill, resume between swap 1 and swap 2, post-swap cleanup resume, abort and writer resume when pause bound is exceeded, and no-op when already partitioned.
- [x] 3.3 Live StarRocks test in `test/external/trace_table_migration_live_test.exs` converting a populated legacy warehouse end-to-end with concurrent spans written during backfill and cutover, verifying zero lost spans, partitioned layout detection flip, valid summaries, and recreated rollups.
