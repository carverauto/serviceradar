## ADDED Requirements

### Requirement: Trace summaries expire with spans by partition
With StarRocks enabled and the warehouse on the partitioned trace layout, `otel_trace_summaries` SHALL belong to the `traces` retention dataset together with `otel_traces`, and its retention SHALL be enforced by keeping the configured number of daily partitions (`partition_live_number`). The warehouse MUST NOT run any row-level `DELETE` against the partitioned `otel_trace_summaries`. Because a summary's partition is its fixed `day`, a summary MAY expire up to about one day before some of its spans; those spans then have no live summary. On the legacy trace layout, summary retention SHALL be unchanged: the unpartitioned table is pruned by the summary worker to the `traces` retention, and the applier sets `partition_live_number` on `otel_traces` only. CNPG trace summary retention is unchanged.

#### Scenario: Retention setting applies to both trace tables on the partitioned layout
- **WHEN** an operator saves a `traces` retention of 30 days on a partitioned warehouse
- **THEN** both `otel_traces` and `otel_trace_summaries` keep 30 daily partitions

#### Scenario: No summary delete on the partitioned layout
- **WHEN** the trace summary refresh runs on a partitioned warehouse
- **THEN** it issues no `DELETE` of any kind against `otel_trace_summaries`

#### Scenario: The legacy layout keeps its pruning
- **WHEN** the trace summary refresh runs on a legacy warehouse
- **THEN** it deletes summaries older than the `traces` retention as before, and the applier leaves the unpartitioned summary table without `partition_live_number`
