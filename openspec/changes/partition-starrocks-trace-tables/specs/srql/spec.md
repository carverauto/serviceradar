## ADDED Requirements

### Requirement: StarRocks trace summary queries prune day partitions
When StarRocks is the trace backend and an `in:otel_trace_summaries` row or stats query carries a time range `[start, end]`, the generated SQL SHALL bound the stored `day` partition column with `day >= date_trunc('day', <start> - H)` and `day <= <end>` in addition to the closed `timestamp` bounds, and SHALL keep `span_count > 0` as a guard, where `H` is the summary writer's late-span horizon. SRQL SHALL receive `H` in the translate request from the writer's single definition and MUST NOT hold its own copy; a StarRocks summary request without `H` SHALL be rejected. The `day` bound SHALL NOT exclude any row that the `timestamp` bounds include. Over the rolling 24-hour window this bound reads at most the partitions from `date(<start> - H)` through `date(<end>)`: three dates near midnight and two otherwise.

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
The StarRocks `otel_trace_summaries` table SHALL be partitioned by day on a stored `day` column and keyed by `(trace_id, day)`. One summary builder SHALL write every row, for the live writer and the upgrade migration alike. `day` SHALL be a UTC midnight assigned when a row is created and MUST NOT change after creation; every span a row owns SHALL lie in its window, and the row SHALL own a span at or after `day`; this fixed day replaces a key of `date_trunc('day', timestamp)` and any move of a summary across midnight. Each row has the window `[day - H, day + 1 day + H)`. Every selected span SHALL belong to exactly one row: among the rows whose window contains it, the one with the smallest `(created_at, day)`, where `created_at` is set when a row is first written and never changes, otherwise a new row; a row created later SHALL NOT take a span an existing row owns. The writer SHALL select, as today, only spans ingested in its window whose `timestamp` is at or after its candidate floor; a span arriving later than that SHALL NOT update an existing row. The builder SHALL give spans that no row owns rows in successive windows, on the UTC date of the earliest such span and on the own date of each such span outside that row's window, in a single write per batch, and the writer's watermark SHALL advance only after that write. A row's aggregates SHALL be computed from the spans that belong to it only, and only the rows that own a selected span SHALL be rewritten, each from all the spans it owns. No row SHALL be written with `span_count = 0`. A future-stamped span is an ordinary span. Every row MUST satisfy `day <= timestamp` and `date(timestamp - H) <= day`. `H` is a code constant; a change to it SHALL ship with a re-derivation of the summary table.

#### Scenario: Late spans across midnight within the horizon
- **WHEN** a trace first summarized at 23:50 receives a span at 00:10 the next day, within the horizon
- **THEN** after the next refresh run the trace has one summary row, under the earlier `day`, with the newer `timestamp`

#### Scenario: A late span stamped before the row's first span
- **WHEN** a trace whose row has `day` D receives, late, a span stamped shortly before D and inside the row's window
- **THEN** the span joins the row keyed by D and no second key is created

#### Scenario: Spans that need more than one new row
- **WHEN** one refresh selects spans of a trace on two days more than one day plus the horizon apart, and no row owns either
- **THEN** the builder creates one row for each, and the watermark advances only after both are written

#### Scenario: A span in two rows' windows
- **WHEN** a trace has rows for days D and D plus one, and a late span lies in both rows' windows
- **THEN** it belongs to the row created first and counts in that row's aggregates only

#### Scenario: A row created later never takes an existing row's spans
- **WHEN** a trace's row of day D plus one owns a span stamped just after midnight, and a late span stamped the evening before creates a row of day D whose window also holds it
- **THEN** that span stays in the row of day D plus one, which is not rewritten, and each span counts in exactly one row

#### Scenario: Rows a selected span cannot reach are not rewritten
- **WHEN** a trace has rows for a Monday and a Friday and a refresh selects a Monday span
- **THEN** only the Monday row is rewritten

#### Scenario: A span stamped in the future
- **WHEN** a trace's first refresh sees an ordinary span and a span stamped more than one day plus the horizon after it
- **THEN** the ordinary span's row is keyed by its own date and the future-stamped span starts a row of its own day

#### Scenario: A span arriving after the candidate floor
- **WHEN** a span is ingested after the candidate floor has passed its timestamp
- **THEN** the refresh does not select it and its row is not updated

### Requirement: StarRocks trace tables are migrated once at upgrade
An existing warehouse SHALL be moved onto the partitioned trace layout by a one-shot step of the StarRocks schema migrator: copy the spans into a new-layout table, re-derive the summaries from the new-layout spans with the shared builder in event-time order, swap the names, recreate `traces_stats_5m` and `spans_red_1h` against the new `otel_traces` with their shipped refresh settings and complete their initial refresh, and drop the old tables. Each run SHALL determine its progress by inspecting the schema of the canonical and temporary tables, not by their names alone, and SHALL resume from the first incomplete step, including after the span swap and before the summary swap, during rollup recreation, and during cleanup. Temporary tables SHALL be dropped only after both rollups have their shipped refresh settings and a completed initial refresh. This step replaces any rebuild through `PartitionRebuild`. It MUST NOT derive summaries from an empty or old-layout span table. A run over a fully migrated warehouse SHALL change nothing. Writes arriving during the step may be lost or summarized late.

#### Scenario: Interrupted before the swaps
- **WHEN** the migration stops while copying spans or deriving summaries and the operator re-runs the migrator
- **THEN** it keeps the copied days, re-derives the summaries from the new-layout span table and completes the migration

#### Scenario: Interrupted between the two swaps
- **WHEN** the span swap succeeded and the summary swap did not
- **THEN** the re-run derives the summaries from the canonical new-layout `otel_traces` when the temporary summary table is missing or incomplete, and swaps them in

#### Scenario: Interrupted during rollup recreation or cleanup
- **WHEN** both swaps succeeded and a rollup is missing, inactive, still on manual refresh or not yet refreshed, or a temporary table remains
- **THEN** the re-run recreates the rollup if needed, applies its shipped refresh ALTERs, completes its initial refresh, and only then drops the remaining temporary tables

#### Scenario: Event-time replay of an out-of-order trace
- **WHEN** a trace has spans stamped Monday 23:00 and Tuesday 02:00, with a horizon of 4 hours
- **THEN** the migration produces one row keyed by Monday with `span_count` 2 and `timestamp` Tuesday 02:00
- **AND** the live writer may key the same trace by Tuesday if the 02:00 span was summarized before the 23:00 span arrived
