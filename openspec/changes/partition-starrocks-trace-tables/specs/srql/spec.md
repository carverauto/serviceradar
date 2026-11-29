## ADDED Requirements

### Requirement: StarRocks trace summary queries prune day partitions
When StarRocks is the trace backend and an `in:otel_trace_summaries` row or stats query carries a time range `[start, end]`, the generated SQL SHALL bound the stored `day` partition column with `day >= date_trunc('day', <start> - H)` and `day <= <end>` in addition to the closed `timestamp` bounds, where `H` is the summary writer's late-span horizon. SRQL SHALL receive `H` in the translate request from the writer's single definition and MUST NOT hold its own copy; a StarRocks summary request without `H` SHALL be rejected. The `day` bound SHALL NOT exclude any row that the `timestamp` bounds include. Over the rolling 24-hour window this bound reads at most the partitions from `date(<start> - H)` through `date(<end>)`: three dates near midnight and two otherwise.

#### Scenario: First page of the traces list reads only recent partitions
- **WHEN** a client sends `in:otel_trace_summaries time:last_24h sort:timestamp:desc limit:20` with StarRocks enabled
- **THEN** the generated SQL bounds `day` from `date_trunc('day', <start> - H)` to `<end>`
- **AND** StarRocks prunes every summary partition outside those days, reading at most three
- **AND** the rows returned are the same as without the `day` bound

#### Scenario: A summary whose newest span is past its day's midnight
- **WHEN** a summary has `day` D and a `timestamp` after D plus one day, within the horizon
- **AND** a query's time range includes that `timestamp`
- **THEN** the StarRocks result includes the summary, exactly as the CNPG builder does for the same window

#### Scenario: Queries without a time range are unchanged
- **WHEN** an `in:otel_trace_summaries` query carries no time range
- **THEN** the generated SQL adds no `day` bound

### Requirement: StarRocks trace summaries keep a fixed partition day
The StarRocks `otel_trace_summaries` table SHALL be partitioned by day on a stored `day` column and keyed by `(trace_id, day)`. One summary builder SHALL write every row, for the live writer and the upgrade migration alike. Each row SHALL own a stored span interval, fixed at creation, inside `[day - H, day + 1 day + H)` and disjoint from the intervals of the trace's other rows. Every span SHALL belong to exactly one row: the existing row whose interval contains it, or a new row. The builder SHALL consume spans that no row owns in successive row windows, creating a row with `day` equal to the UTC date of the earliest such span and repeating until every selected span has a row, and the writer's watermark SHALL advance only after that. A row's aggregates SHALL be computed from its own spans only. `day` MUST NOT change after creation. A span is visible when its `timestamp` is at most the current time plus the clock-skew allowance; later spans SHALL be deferred from every selection and aggregate until the clock passes them, and the refresh SHALL run for such spans even when nothing new was ingested. Every row MUST satisfy `day <= timestamp` and `date(timestamp - H) <= day`, and the builder SHALL record each split.

#### Scenario: Late spans across midnight within the horizon
- **WHEN** a trace first summarized at 23:50 receives a span at 00:10 the next day, within the horizon
- **THEN** after the next refresh run the trace has one summary row, under the earlier `day`, with the newer `timestamp`

#### Scenario: A late span stamped before the row's first span
- **WHEN** a trace whose row has `day` D receives, late, a span stamped shortly before D and inside the row's interval
- **THEN** the span joins the row keyed by D and no second key is created

#### Scenario: Spans that need more than one new row
- **WHEN** one refresh selects spans of a trace on two days more than one day plus the horizon apart, and no row owns either
- **THEN** the builder creates one row for each, and the watermark advances only after both are written

#### Scenario: A span in two rows' windows
- **WHEN** a span lies in the windows of two rows of its trace
- **THEN** it counts in the aggregates of the one row whose interval contains it, and in no other

#### Scenario: A span from a host whose clock runs ahead
- **WHEN** a trace's first refresh sees an ordinary span and a span stamped beyond the current time plus the clock-skew allowance
- **THEN** the row's `day` is the date of the ordinary span and its aggregates exclude the future-stamped span
- **AND** a later refresh adds that span once the clock passes it, even if no span was ingested in that refresh's window

### Requirement: StarRocks trace tables are migrated once at upgrade
An existing warehouse SHALL be moved onto the partitioned trace layout by a one-shot step of the StarRocks schema migrator: create the new tables under temporary names, copy the spans, re-derive the summaries from the copied spans with the shared builder, swap the names, recreate and refresh `traces_stats_5m` and `spans_red_1h` against the new `otel_traces`, and drop the old tables. The step MUST be safe to re-run after a failure, discarding leftover temporary tables. Writes arriving during the step may be lost or summarized late.

#### Scenario: A failed migration is re-run
- **WHEN** the migration stops before the swap and the operator re-runs the migrator
- **THEN** it discards the leftover temporary tables and completes the migration

#### Scenario: Rollups after the migration
- **WHEN** the migration has swapped the trace tables
- **THEN** both trace rollups exist over the new `otel_traces` and are refreshed, and their reads go to the raw table until they are fresh
