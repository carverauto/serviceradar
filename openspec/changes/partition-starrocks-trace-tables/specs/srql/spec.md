## ADDED Requirements

### Requirement: StarRocks trace summary queries prune day partitions
When StarRocks is the trace backend, the trace summary cutover is complete, and an `in:otel_trace_summaries` row or stats query carries a time range `[start, end]`, the generated SQL SHALL read `otel_trace_summaries_by_day` and bound its stored `day` partition column with `day >= date_trunc('day', <start> - H)` and `day <= <end>` in addition to the closed `timestamp` bounds, where `H` is the summary writer's late-span horizon. SRQL SHALL receive `H` in the translate request from the writer's single definition and MUST NOT hold its own copy. Without `H` in the request, SRQL SHALL read the legacy `otel_trace_summaries` table and add no `day` bound. The `day` bound SHALL NOT exclude any row that the `timestamp` bounds include. Over the rolling 24-hour window this bound reads at most the partitions from `date(<start> - H)` through `date(<end>)`: three dates near midnight and two otherwise.

#### Scenario: First page of the traces list reads only recent partitions
- **WHEN** a client sends `in:otel_trace_summaries time:last_24h sort:timestamp:desc limit:20` with StarRocks enabled after cutover
- **THEN** the generated SQL bounds `day` from `date_trunc('day', <start> - H)` to `<end>`
- **AND** StarRocks prunes every summary partition outside those days, reading at most three
- **AND** the rows returned are the same as without the `day` bound

#### Scenario: A summary whose newest span is past its day's midnight
- **WHEN** a summary has `day` D and a `timestamp` after D plus one day, within the horizon
- **AND** a query's time range includes that `timestamp`
- **THEN** the StarRocks result includes the summary, exactly as the CNPG builder does for the same window

#### Scenario: Before cutover the query is unchanged
- **WHEN** the translate request carries no horizon, because the cutover marker is not complete
- **THEN** the generated SQL reads `otel_trace_summaries` and adds no `day` bound

#### Scenario: Queries without a time range are unchanged
- **WHEN** an `in:otel_trace_summaries` query carries no time range
- **THEN** the generated SQL adds no `day` bound

### Requirement: StarRocks trace summaries keep a fixed partition day
The StarRocks trace summaries SHALL be stored in `otel_trace_summaries_by_day`, partitioned by day on a stored `day` column and keyed by `(trace_id, day)`. One summary builder SHALL write every row, for the live writer, the rebuild's backfill and its catch-up alike. It SHALL assign `day` once, when a trace is first summarized, as the UTC date of its earliest visible span known then, and MUST NOT change it afterwards. A span is visible when its `timestamp` is at most the current time plus the clock-skew allowance; later spans SHALL be deferred from every selection and aggregate until the clock passes them. Each span SHALL be written into the greatest existing row of its trace whose window `[day - H, day + 1 day + H)` contains it, and only a span in no such window SHALL start a new row. Every row MUST satisfy `day <= timestamp` and `date(timestamp - H) <= day`, and the builder SHALL record each split.

#### Scenario: Late spans across midnight within the horizon
- **WHEN** a trace first summarized at 23:50 receives a span at 00:10 the next day, within the horizon
- **THEN** after the next refresh run the trace has one summary row, under the earlier `day`, with the newer `timestamp`

#### Scenario: A late span stamped before the row's first span
- **WHEN** a trace whose row has `day` D receives, late, a span stamped shortly before D and within the horizon
- **AND** the span is summarized by the writer, the backfill or the catch-up
- **THEN** the span joins the row keyed by D and no second key is created

#### Scenario: A span beyond the horizon
- **WHEN** a trace receives a span whose `timestamp` is at least one day plus the horizon after its row's `day`
- **THEN** the writer leaves the existing row in place and writes a second row under a later `day`
- **AND** records a split

#### Scenario: A span from a host whose clock runs ahead
- **WHEN** a trace's first refresh sees an ordinary span and a span stamped beyond the current time plus the clock-skew allowance
- **THEN** the row's `day` is the date of the ordinary span and its aggregates exclude the future-stamped span
- **AND** a later refresh adds that span once the clock passes it

### Requirement: StarRocks trace summaries cut over on a durable marker
On an existing warehouse, the legacy unpartitioned `otel_trace_summaries` SHALL remain the authoritative read target for every summary reader until the rebuild has finished its final catch-up and written a durable cutover marker; only the completed marker SHALL select `otel_trace_summaries_by_day`. Before the final catch-up the rebuild SHALL stop the summary writer and wait until every span ingested before that point is committed and visible. The legacy table MUST NOT be dropped before the marker is complete.

#### Scenario: Readers during the rebuild
- **WHEN** an existing warehouse upgrades and its summaries are being re-derived from `otel_traces`
- **THEN** readers keep reading the legacy table without a `day` bound until the marker is complete

#### Scenario: An interrupted rebuild
- **WHEN** the rebuild stops before writing the marker
- **THEN** readers stay on the legacy table and the next run resumes the rebuild

#### Scenario: A span batch in flight at the drain
- **WHEN** a span batch stamped before the drain commits while the rebuild waits
- **THEN** the final catch-up or the resumed writer summarizes its spans
