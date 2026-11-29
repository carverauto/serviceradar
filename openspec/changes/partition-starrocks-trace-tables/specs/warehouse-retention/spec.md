## ADDED Requirements

### Requirement: Trace summaries expire with spans by partition
With StarRocks enabled, `otel_trace_summaries` SHALL belong to the `traces` retention dataset together with `otel_traces`, and its retention SHALL be enforced by keeping the configured number of daily partitions (`partition_live_number`). The warehouse MUST NOT run a row-level `DELETE` to expire trace summaries. CNPG trace summary retention is unchanged.

#### Scenario: Retention setting applies to both trace tables
- **WHEN** an operator saves a `traces` retention of 30 days
- **THEN** both `otel_traces` and `otel_trace_summaries` keep 30 daily partitions

#### Scenario: No summary delete job on the warehouse
- **WHEN** the trace summary refresh runs with StarRocks enabled
- **THEN** it issues no retention `DELETE` against `otel_trace_summaries`
