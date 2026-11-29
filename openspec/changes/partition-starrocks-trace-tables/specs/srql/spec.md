## ADDED Requirements

### Requirement: StarRocks trace summary queries prune day partitions
When StarRocks is the trace backend, the trace summary cutover is complete, and an `in:otel_trace_summaries` row or stats query carries a time range `[start, end]`, the generated SQL SHALL bound the stored `day` partition column with `day >= date_trunc('day', <start> - H)` and `day <= <end>` in addition to the closed `timestamp` bounds, where `H` is the summary writer's late-span horizon. SRQL SHALL receive `H` in the translate request from the writer's single definition and MUST NOT hold its own copy. Without `H` in the request, SRQL SHALL add no `day` bound. The `day` bound SHALL NOT exclude any row that the `timestamp` bounds include.

#### Scenario: First page of the traces list reads only recent partitions
- **WHEN** a client sends `in:otel_trace_summaries time:last_24h sort:timestamp:desc limit:20` with StarRocks enabled after cutover
- **THEN** the generated SQL bounds `day` from `date_trunc('day', <start> - H)` to `<end>`
- **AND** StarRocks prunes every summary partition outside those days

#### Scenario: A summary whose newest span is past its day's midnight
- **WHEN** a summary has `day` D and a `timestamp` after D plus one day, within the horizon
- **AND** a query's time range includes that `timestamp`
- **THEN** the StarRocks result includes the summary, exactly as the CNPG builder does for the same window

#### Scenario: Before cutover the query is unchanged
- **WHEN** the translate request carries no horizon, because the cutover marker is not complete
- **THEN** the generated SQL adds no `day` bound

#### Scenario: Queries without a time range are unchanged
- **WHEN** an `in:otel_trace_summaries` query carries no time range
- **THEN** the generated SQL adds no `day` bound

### Requirement: StarRocks trace summaries keep a fixed partition day
The StarRocks `otel_trace_summaries` table SHALL be partitioned by day on a stored `day` column and keyed by `(trace_id, day)`. The summary writer SHALL assign `day` once, when a trace is first summarized, as the UTC date of its earliest known span, and MUST NOT change it afterwards. Every row MUST satisfy `day <= timestamp` and `date(timestamp - H) <= day`. A span that would break the second condition for the trace's existing row SHALL be summarized in a new row under a later `day`, and the writer SHALL record each such split.

#### Scenario: Late spans across midnight within the horizon
- **WHEN** a trace first summarized at 23:50 receives a span at 00:10 the next day, within the horizon
- **THEN** after the next refresh run the trace has one summary row, under the earlier `day`, with the newer `timestamp`

#### Scenario: A span beyond the horizon
- **WHEN** a trace receives a span whose `timestamp` is at least one day plus the horizon after its row's `day`
- **THEN** the writer leaves the existing row in place and writes a second row under a later `day`
- **AND** records a split

#### Scenario: Existing warehouses switch on a durable marker
- **WHEN** an existing warehouse upgrades and its summaries are being re-derived from `otel_traces`
- **THEN** readers keep the current read path without a `day` bound until the rebuild records completion
- **AND** an interrupted rebuild resumes on the next run without changing what readers see
