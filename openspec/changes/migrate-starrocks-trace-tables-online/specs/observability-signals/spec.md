## ADDED Requirements

### Requirement: Legacy StarRocks trace warehouses migrate online to the partitioned layout
An existing StarRocks warehouse on the legacy trace layout SHALL be convertible online to the partitioned trace layout (`otel_traces` sorted by `(timestamp, trace_id)` with `trace_id` bloom filter, and `otel_trace_summaries` keyed by `(trace_id, day)` and partitioned by `day`) through a background, PostgreSQL-advisory-locked, resumable migration off the pod startup path. During backfill and catch-up, the legacy tables SHALL continue serving reads and writes while the migration copies in-retention spans in throttled hour-bounded statements and derives partitioned summaries ascending by event-time day using the partitioned summary builder. Before swapping tables, the migration SHALL pause warehouse span writers and the trace summary worker for a bounded window while NATS JetStream retains incoming spans, drain in-flight span loads, run a final catch-up and affected-day summary derivation, and abort without swapping (resuming writers immediately) if the pause bound is exceeded. When the final catch-up finishes within the bound, the migration SHALL swap `otel_traces` and then `otel_trace_summaries`, invalidate cached `TraceLayout` state across cluster nodes, align the summary refresh watermark, resume writers, recreate `traces_stats_5m` and `spans_red_1h`, apply `traces` retention to `otel_trace_summaries`, and drop the swapped-out legacy tables.

#### Scenario: Online conversion preserves all spans and flips layout cleanly
- **WHEN** the online trace table migration runs against a populated legacy StarRocks warehouse while spans continue arriving during backfill
- **THEN** every in-retention span (including spans written during backfill and catch-up) is present in the swapped-in partitioned `otel_traces`
- **AND** `otel_trace_summaries` contains valid partitioned summaries for all retained traces
- **AND** `TraceLayout.current/0` reports `:partitioned` with no mixed-layout reader errors during the switch
- **AND** `traces_stats_5m` and `spans_red_1h` are recreated on the new span table and legacy staging tables are dropped

#### Scenario: Pause bound exceeded aborts cleanly without swapping
- **WHEN** draining in-flight span writes or running the final catch-up cannot complete within the configured pause bound
- **THEN** the migration does NOT swap `otel_traces` or `otel_trace_summaries`
- **AND** warehouse span writers and the trace summary worker are immediately resumed
- **AND** the legacy tables remain authoritative so a subsequent run can retry and resume from the already-backfilled staging tables

#### Scenario: Interrupted migration resumes from warehouse state
- **WHEN** a migration run stops after partial hourly backfill, after swapping `otel_traces` before `otel_trace_summaries`, or after swapping both tables before dropping legacy tables and restoring rollups
- **THEN** a subsequent run inspects warehouse table layouts and resumes from the remaining stage without re-copying completed hours or losing spans

#### Scenario: Already partitioned warehouse is a no-op
- **WHEN** the online trace table migration runs against a warehouse already on the partitioned layout with no staging tables left behind
- **THEN** it issues no DDL and returns `{:ok, :already_partitioned}`
