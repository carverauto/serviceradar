## ADDED Requirements

### Requirement: StarRocks trace summary queries prune day partitions
When StarRocks is the trace backend on the partitioned trace layout and an `in:otel_trace_summaries` row or stats query carries a time range `[start, end]`, the generated SQL SHALL bound the stored `day` partition column with `day >= date_trunc('day', <start> - H)` and `day <= <end>` in addition to the closed `timestamp` bounds, where `H` is the summary writer's late-span horizon. SRQL SHALL receive `H` and the warehouse's trace layout (`legacy` or `partitioned`) in the translate request from core's single definition and MUST NOT hold its own copy of either; a StarRocks summary request without `H` SHALL be rejected. On the legacy layout the generated SQL SHALL be the SQL generated before this change, with no `day` bound; when core cannot read the layout it SHALL send `legacy`. The `day` bound SHALL NOT exclude any row that the `timestamp` bounds include. Over the rolling 24-hour window this bound reads at most the partitions from `date(<start> - H)` through `date(<end>)`: three dates near midnight and two otherwise.

#### Scenario: First page of the traces list reads only recent partitions
- **WHEN** a client sends `in:otel_trace_summaries time:last_24h sort:timestamp:desc limit:20` with StarRocks enabled
- **THEN** the generated SQL bounds `day` from `date_trunc('day', <start> - H)` to `<end>`
- **AND** StarRocks prunes every summary partition outside those days, reading at most three
- **AND** the rows returned are the same as without the `day` bound

#### Scenario: A summary whose newest span is past its day's midnight
- **WHEN** a summary has `day` D and a `timestamp` after D plus one day, within the horizon
- **AND** a query's time range includes that `timestamp`
- **THEN** the StarRocks result includes the summary, exactly as the CNPG builder does for the same window

#### Scenario: The legacy layout is queried as before
- **WHEN** the warehouse is on the legacy trace layout and a client sends `in:otel_trace_summaries time:last_24h`
- **THEN** the generated SQL is the SQL generated before this change, with no `day` bound

#### Scenario: Queries without a time range are unchanged
- **WHEN** an `in:otel_trace_summaries` query carries no time range
- **THEN** the generated SQL adds no `day` bound

### Requirement: StarRocks trace summaries keep a fixed partition day
On the partitioned trace layout the StarRocks `otel_trace_summaries` table SHALL be partitioned by day on a stored `day` column and keyed by `(trace_id, day)`. One summary builder SHALL write every row. `day` SHALL be a UTC midnight assigned when a row is created and MUST NOT change after creation; every span a row owns SHALL lie in its window, and the row SHALL own a span at or after `day`; this fixed day replaces a key of `date_trunc('day', timestamp)` and any move of a summary across midnight. Each row has the window `[day - H, day + 1 day + H)`. Every selected span SHALL belong to exactly one row: among the rows whose window contains it, the one with the smallest `(created_at, day)`, where `created_at` is set when a row is first written and never changes, otherwise a new row; a row created later SHALL NOT take a span an existing row owns. The writer SHALL select, as today, only spans ingested in its window whose `timestamp` is at or after its candidate floor; a span arriving later than that SHALL NOT update an existing row. The builder SHALL give spans that no row owns rows in successive windows, on the UTC date of the earliest such span and on the own date of each such span outside that row's window, in a single write per batch, and the writer's watermark SHALL advance only after that write. A row's aggregates SHALL be computed from the spans that belong to it only, and only the rows that own a selected span SHALL be rewritten, each from all the spans it owns. No row SHALL be written with `span_count = 0`. A future-stamped span is an ordinary span. Every row MUST satisfy `day <= timestamp` and `date(timestamp - H) <= day`. `H` is a code constant; a change to it SHALL ship with a re-derivation of the summary table.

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

### Requirement: StarRocks trace layout per warehouse
Each StarRocks warehouse SHALL have one trace layout, `legacy` or `partitioned`, determined from the tables themselves: `partitioned` exactly when `otel_trace_summaries` has the primary key `(trace_id, day)` and `otel_traces` is sorted by `(timestamp, trace_id)`. No separate marker SHALL decide it, and the layout SHALL become `partitioned` only once both tables are swapped in. Schema version 0047 SHALL give a warehouse whose `otel_traces` and `otel_trace_summaries` both hold no rows the partitioned layout, by swapping in empty partitioned tables, copying no history, and recreating `traces_stats_5m` and `spans_red_1h` on their shipped refresh schedule without depending on the warehouse reporting their status; any span written between its emptiness check and the swap SHALL be kept and summarized. A warehouse whose trace tables hold any row SHALL be left on the legacy layout: 0047 MUST issue no DDL and copy nothing there, and SHALL be recorded without delaying startup. Every warehouse trace reader and writer SHALL follow the layout, and on the legacy layout each SHALL behave as it did before this change: the summary writer, its expiry, the retention applier, the JSON:API summaries index and SRQL. A node MAY act on a layout up to one minute old; a writer acting on a stale layout SHALL fail without writing rather than write the other layout's shape.

#### Scenario: A new install
- **WHEN** the schema migrator runs 0047 over trace tables that hold no rows
- **THEN** both tables are on the partitioned layout within seconds, no history is copied, no temporary table remains, and both trace rollups are active on their shipped schedule

#### Scenario: An upgrade of a warehouse with trace data
- **WHEN** the schema migrator runs 0047 on a warehouse whose trace tables hold rows
- **THEN** it issues no DDL, records 0047, and the warehouse stays on the legacy layout with every trace reader and writer behaving as before

#### Scenario: A span written while 0047 swaps the tables
- **WHEN** a span is written after 0047 finds the tables empty and before it swaps the span table
- **THEN** the span is in the partitioned `otel_traces` afterwards and the summary worker summarizes it

#### Scenario: Interrupted after the summary table was swapped
- **WHEN** 0047 stops after swapping the summary table and before it finishes
- **THEN** the next run completes the partitioned layout whatever the tables hold by then

#### Scenario: Interrupted before the summary table was swapped
- **WHEN** 0047 stops after creating its temporary tables and before swapping, and rows arrive before the next run
- **THEN** the next run drops the temporary tables and leaves the warehouse on the legacy layout
