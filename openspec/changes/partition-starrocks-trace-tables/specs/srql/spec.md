## ADDED Requirements

### Requirement: StarRocks trace summary queries prune day partitions
When StarRocks is the trace backend and an `in:otel_trace_summaries` query carries a time range, the generated SQL SHALL bound the stored `day` partition column with `day >= date_trunc('day', <start>)` and `day <= <end>` in addition to the closed `timestamp` bounds, so that StarRocks reads only the day partitions the window touches. The `day` bound SHALL be derived only from the query's time range and the stored invariant `day = date_trunc('day', timestamp)`, and SHALL NOT exclude any row that the `timestamp` bounds include.

#### Scenario: First page of the traces list reads only the window's partitions
- **WHEN** a client sends `in:otel_trace_summaries time:last_24h sort:timestamp:desc limit:20` with StarRocks enabled
- **THEN** the generated SQL bounds `day` to the window's first and last day
- **AND** StarRocks prunes every summary partition outside those days

#### Scenario: A window crossing midnight returns the same rows as CNPG
- **WHEN** a summary query's time range spans two calendar days
- **THEN** the StarRocks result contains exactly the rows the CNPG builder returns for the same window

#### Scenario: Queries without a time range are unchanged
- **WHEN** an `in:otel_trace_summaries` query carries no time range
- **THEN** the generated SQL adds no `day` bound

### Requirement: StarRocks trace summaries hold one row per trace
The StarRocks `otel_trace_summaries` table SHALL be partitioned by day on a stored `day` column equal to `date_trunc('day', timestamp)` and keyed by `(trace_id, day)`. When a summary's newest span moves it into a later day, the summary writer MUST remove the trace's row from the earlier day in the same refresh run, after writing the new row, so that outside a refresh run every trace has exactly one summary row.

#### Scenario: A trace whose newest span crosses midnight
- **WHEN** a trace summarized at 23:50 on one day receives a span at 00:10 on the next day
- **THEN** after the next refresh run the trace has one summary row, in the later day, with the newer timestamp

#### Scenario: Late spans within the same day
- **WHEN** a trace receives late spans that stay within its summary's day
- **THEN** the refresh replaces the trace's row in place and writes no delete
