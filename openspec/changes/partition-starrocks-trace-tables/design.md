# Design: Partition the StarRocks trace tables

## Context

Both trace tables are defined in `priv/starrocks/0022_otel_traces.sql`.
EventWriter writes spans to `otel_traces`. `RefreshTraceSummariesWorker`,
through `ServiceRadar.Analytics.StarRocks.TraceSummaries.upsert/4`, derives one
summary row per trace into `otel_trace_summaries`. A run summarizes only the
spans inside a candidate floor (`@candidate_floor_seconds`, 4 hours before the
run's window end). A summary's `timestamp` is the newest such span's, so it
moves forward as late spans arrive. The worker's ingest-time watermark
(`observability_watermarks`, key `trace_summaries`) advances only when a run
succeeds, and `run_warehouse_upsert/2` skips the upsert when
`any_ingested?/3` finds no span ingested in the window.

0022 states the reason the summary table was left unpartitioned: "a summary's
timestamp is the newest span's and moves as late spans arrive, so a day
partition would split one trace across two rows." This design resolves that
tension by partitioning on a day that does not move.

The only StarRocks installations are our own demo environments, so the
upgrade is a one-shot migration rather than a zero-downtime cutover.

Measurements (our own demo environment, StarRocks shared-data, compute nodes
with a full data cache), by class:

| Query | Rows read | Cold | Warm |
| --- | --- | --- | --- |
| summaries, 24h window, newest 20 | about a full day of summaries | seconds, almost all remote I/O | tens of ms |
| spans, `MAX(timestamp)` over 1 day | the whole day's spans | seconds | tens of ms |
| spans, 24h window, newest 20 | most of the day's spans | seconds | about a second |
| summaries, retention `DELETE` | whole table | seconds per hourly run | -- |

## Goals / Non-Goals

- Goal: the traces list's first page over the rolling 24-hour window reads at
  most the summary partitions from `date(start - H)` through `date(end)`:
  three dates near midnight, two otherwise. It does not read compacted
  rowsets spanning the whole retention, and its 24-hour results are
  unchanged.
- Goal: time-bounded span scans (newest-first listings, high-water probes)
  prune within a day partition.
- Goal: StarRocks trace detail stays fast and always time-bounded.
- Goal: summary retention becomes partition expiry, not a `DELETE`.
- Non-goal: changing CNPG, the CNPG SRQL row shapes, CNPG trace detail, or
  rollup semantics.
- Non-goal: a zero-downtime upgrade.
- Non-goal: data-cache sizing or disk placement on compute nodes.

## Terms and invariants

`H` is the late-span horizon: the candidate floor the writer already uses,
exposed as `TraceSummaries.horizon_seconds/0`. It is the single definition.
SRQL and web-ng receive it from that module; neither holds a literal.

A row with day `D` has the **row window** `W(D) = [D - H, D + 1 day + H)`.
Each row also stores `created_at`, the instant it was first written, to the
microsecond and later than every earlier batch's, which never changes.
Creation order across nodes relies on NTP-synced clocks: skew larger than
the interval between two batches touching the same trace can misorder
their rows. A span **belongs** to the row of its trace, among those whose
window contains it, with the smallest `(created_at, day)`: the first-created
row wins. A span no row contains starts a new row (Decision 2). A row created
later therefore never takes a span an existing row owns, and rows only gain
spans; no row is emptied, retired or left stale. A span counts in at most one
row, and a row's aggregates are
computed from the spans that belong to it and no others. A span stamped in
the future is an ordinary span: if it lies outside every row's window it
starts a row of its own day, so the window bound below still holds. Only
spans the writer selects (Decision 2) create or update rows; a span that
arrives too late to be selected may have no row.

Every StarRocks summary row therefore satisfies, with `day` a UTC midnight:

- **I1** `day <= timestamp`, because a row is created owning a span on or
  after its day, keeps it, and `timestamp` is its newest span.
- **I2** `timestamp - H < day + 1 day`, that is `date(timestamp - H) <= day`,
  because every span it owns lies in `W(D)`.

Readers rely on nothing else.

## Decisions

### Decision 1: Partition summaries on a fixed `day`

`otel_trace_summaries` gains `day DATETIME NOT NULL`:

```
PRIMARY KEY (trace_id, day)
PARTITION BY date_trunc('day', day)
DISTRIBUTED BY HASH(trace_id) BUCKETS <right-sized per 0039>
ORDER BY (`timestamp`)
"bloom_filter_columns" = "trace_id"
```

A StarRocks primary-key table must include its partition column in the key.
`day` is a UTC midnight assigned once, when the row is created (Decision 2
says which), and never changed afterwards, so a summary row never moves
partition. The row-key invariant is that every span the row owns lies in
its window `W(day)`, and that it owns a span at or after `day` (I1, I2). The
key need not be the date of the row's earliest span: a candidate row of a
batch can keep only spans near the end of its window. Late spans upsert the row in place under
its existing `(trace_id, day)`, as they upsert on `trace_id` today. There is
no insert-then-delete, so no row moves key and no span is ever counted in
two rows. One trace can still have several rows on different days, for
example when a span arrives after an earlier row's window has ended; the
list shows each.

This fixed day is the decision, approved by the user, and it
supersedes three things the original request named: the key
`day = date_trunc('day', timestamp)`, the insert-then-delete move of a
summary across midnight, and a list link carrying the row's timestamp. A
trace summarized at 23:50 and updated at 00:10 stays under the earlier day's
key, and the list link carries `day` (Decision 5). The moving-day scheme is
listed under the rejected alternatives with its reasons.

### Decision 2: One builder assigns every span to exactly one row

One SQL builder in `TraceSummaries` writes every summary row, for the live
writer and for the migration's re-derivation alike. Its input is a set of
**selected spans** per trace. The writer selects, as today, the spans
ingested in its window (`created_at` in `(from, to]`) whose `timestamp` is
at or after the candidate floor, the four-hour window before the run's end.
A span that arrives later than that, stamped before the floor, is not
selected and does not update an existing row, exactly as today; it counts
in its row only when that row is next recomputed because of a selected span.
The migration selects every span of one event-time day (Decision 7).

For each batch of selected spans, in a single pass and one warehouse write:

1. Look up the rows of each touched trace whose window can contain a
   selected span (for example, with `H` of 4 hours, a Tuesday 02:00 span can
   belong to a Monday row, whose window ends at Tuesday 04:00), and find
   each selected span's owner among them. A span stamped earlier than a
   row's other spans, but inside its window, joins that row and leaves its
   key alone. A late span in the overlapping windows of two rows counts in
   the one created first.
2. For the selected spans no existing row owns, make candidate rows: one on
   the date `D0` of the earliest of them, and one on the own date of each of
   them outside `W(D0)`. Candidates share the batch's `created_at`, so among
   them the earlier day wins.
3. Apply the same ownership rule over existing and candidate rows. Insert
   only the candidates that own a selected span.
4. Rewrite only the rows that own a selected span: the existing owners and
   the inserted candidates, each from every span it owns under the rule.
   The lookup of step 1 is wider than this write set: a row that owns no
   selected span, such as a Friday row when a Monday span is selected, is
   not rewritten.

There is no write-then-check loop. The write takes only the selected spans
inside the range read first; one bounds check after it re-reads the
selected spans and fails the run if any now lies outside that range (a span
that arrived in between), so the watermark holds even though the INSERT
succeeded and the next run covers that span. The watermark advances only
after the write and that check succeed; a failed statement fails the run
and the watermark holds. A
span batch that commits after a run's write with an ingest time before the
run's window end is still covered only by the worker's existing 120-second
ingest overlap, as before this change.

A span outside every row's window therefore does not reattach to an
older partition: it gets a row under its own day, which the list shows as a
separate entry. That happens to a trace that still emits spans more than `H`
past the end of its first row's day, for example one that starts in the last
hours before midnight and runs past `H` after it. Today's summary of such a
trace covers only the spans inside the candidate floor, so no summary
content is lost relative to the current behavior. How often it happens is
measured from the resulting rows (task 7.3); there is no runtime counter.

### Decision 3: Sort spans by time within a day; look up trace ids with a bloom filter

`otel_traces` keeps `PRIMARY KEY (trace_id, span_id, timestamp)` and
`PARTITION BY date_trunc('day', timestamp)`. It changes to
`ORDER BY (timestamp, trace_id)` and adds `"bloom_filter_columns" = "trace_id"`.

Time-bounded scans (`MAX(timestamp)` high-water probes, newest-first span
listings, the rollups' per-day refresh) then prune segments and pages by zone
map within the day. A StarRocks trace detail span lookup is a
partition-pruned, hash-bucket-pruned scan of a short window filtered by the
`trace_id` bloom filter, which replaces the old leading-`trace_id` short key.
StarRocks trace detail always sends a time bound (Decision 5). The change is
measured before and after on trace detail (see tasks).

### Decision 4: SRQL bounds `day` from the time window and the passed horizon

`summary_rows_sql` and `summary_stats_sql` in
`rust/srql/src/query/starrocks/traces.rs` add, whenever a time range
`[start, end]` on `timestamp` is present:

```
day >= date_trunc('day', <start> - INTERVAL H SECOND) AND day <= <end>
```

next to the existing closed `timestamp` bounds. It cannot drop a row the
`timestamp` bounds keep: for such a row, I1 gives `day <= timestamp <= end`,
and I2 gives `day >= date(timestamp - H) >= date(start - H)`. A predicate on
`timestamp` alone cannot prune a table partitioned on `day`. For
`time:last_24h` with `H` of a few hours this reads the partitions from
`date(start - H)` through `date(end)`: three dates when `start - H` falls
before the previous midnight (in the first `H` hours after midnight), two
otherwise. The 24-hour results are unchanged.

The horizon is passed in the translate request. Core builds that option in
one place, `TraceSummaries.srql_options/0`, used by both translate entry points
(core's `SrqlRunner` and web-ng's SRQL client) in StarRocks mode. SRQL has no
literal of its own; a StarRocks summary request without the horizon is
rejected rather than translated without the bound.

`H` is a code constant, not a setting, and is neither raised nor lowered on
its own: stored rows' ownership and windows were computed with it, and a
different `H` would reassign spans between existing rows and break I2 for
rows written under the old value. A change to `H` must ship with a
re-derivation of the summary table, which the 0047 step's derive path
performs; the `horizon_seconds/0` doc states this.

Span queries need no new predicate: `otel_traces` is partitioned on an
expression of `timestamp`, which StarRocks already prunes on.

### Decision 5: StarRocks trace detail is bounded by the fixed day

The StarRocks summary row shape gains `day`. The CNPG shape is unchanged. The
traces list link carries `day` when the row has one. Because `day` never
changes, a link opened at any later time still names the row's key.

On the StarRocks backend `TraceLive.Show` loads in this order:

1. With `day = D`: `in:otel_trace_summaries trace_id:"<id>"
   time:[D, D + 1 day + H]`, limited to the number of dates from
   `date(D - H)` through `date(D + 1 day + H)`. By I1 and I2 the row keyed
   `(trace_id, D)` lies in that window, and only rows whose day lies in that
   range can match it, so the limit returns all of them. The page takes the
   row whose `day` equals `D`, an exact key match; a neighbouring split row
   of the same trace is never taken in its place. Decision 4 turns the query
   into a lookup of at most three partitions.
2. On a miss (no row has `day = D`, for example because it expired), or with
   no `day` (shared or older links): the unbounded
   `in:otel_trace_summaries trace_id:"<id>" sort:timestamp:desc limit:1`,
   served by the `trace_id` bloom filter in every retained partition. For a
   split trace it returns the newest row.
3. The span query uses the window `derive_span_window/1` derives from the
   summary and reads the spans of the trace id in it, the whole trace as
   today, not only the spans the selected row owns, under the page's
   existing 1,000-span cap and truncation notice. Spans of every row of the
   trace are eligible within that cap. For a split trace the span list can
   therefore include spans counted in another row's aggregates; that is
   accepted. When there is no summary, or the summary carries no usable times,
   it uses `[D, D + 1 day + H]` padded as today when `D` is known, otherwise
   the last day. On StarRocks the span query always carries its time
   predicate.
4. With no spans in that window, the page renders the existing states: the
   summary's span-expired state when a summary was found, `:not_found`
   otherwise.

On the CNPG backend trace detail keeps today's behavior: rows carry no `day`,
the summary lookup is unbounded, and with no summary the span query carries
no time clause.

### Decision 6: Retention by partition count

`otel_trace_summaries` joins `otel_traces` under the `traces` dataset in
`ServiceRadar.Analytics.StarRocks.Retention`, so the stored retention setting
sets `partition_live_number` on both. The warehouse branch of the summary
`DELETE` (`TraceSummaries.prune/2` from `RefreshTraceSummariesWorker`) is
removed. No path issues a row-level `DELETE` against the StarRocks summary
table any more; nothing moves a row between partitions. The CNPG branch and
the CNPG `DataRetentionWorker` are unchanged.

A summary's partition is its fixed `day`, while its spans sit in the
partitions of their own timestamps, up to `1 day + H` later. At the retention
boundary a summary can therefore expire up to about a day before some of its
spans. Those spans have no live summary, and trace detail reaches them
through the raw-span path of Decision 5 step 3. This is accepted; no
ownership or retention rule extends the summary's life.

### Decision 7: A one-shot migration at upgrade

The StarRocks schema migrator runs version 0047 as a code step rather than a
SQL file, because the summaries are re-derived with the Decision 2 builder.
Each run starts by inspecting the schema of `otel_traces`,
`otel_trace_summaries` and their `__0047` counterparts (partition column, sort
key and columns from `information_schema`), not by trusting the temporary
names, and continues from the first step whose result is not there:

1. **Spans copied.** If `otel_traces` has the old layout: create
   `otel_traces__0047` with the new layout unless a table of that name with
   the new layout exists (any other `otel_traces__0047` is dropped first), then
   copy in-retention spans into it one hour per statement, re-sorting them by
   the new key. Discover days from partition metadata and run planning and
   verification counts one UTC day per statement. The copy is planned from
   the source's in-retention row count per hour, saved for the pass. An hour the copy already holds as many rows
   of is skipped, and after copying every planned hour must hold at least its
   planned count (later arrivals can only add rows); the live source is not
   counted again. A copy is an upsert on the primary key, so a repeated hour
   is harmless.
2. **Summaries derived.** The source is the new-layout span table: the
   canonical `otel_traces` once it has the new layout, otherwise
   `otel_traces__0047` once this run's copy has been verified against its
   plan. The step
   never derives from an empty or old-layout span table. If
   `otel_trace_summaries` has the old layout, drop any
   `otel_trace_summaries__0047`, create it with the new layout and derive into
   it with the builder, one event-time day per statement in ascending order.
   A run interrupted here starts this step over. No summary row is copied.
3. **Rollups dropped, spans swapped.** If `otel_traces` has the old layout:
   plan, copy and verify the spans again as in step 1, with a new saved
   per-hour plan, then drop `traces_stats_5m` and `spans_red_1h` and swap
   `otel_traces` with `otel_traces__0047`.
4. **Summaries swapped.** If `otel_trace_summaries` has the old layout, swap
   it with `otel_trace_summaries__0047`. A run interrupted between steps 3 and
   4 finds the spans already in the new layout under the canonical name, and
   step 2 re-derives from them if the temporary summary table is missing or
   incomplete.
5. **Rollups recreated.** For each of `traces_stats_5m` and `spans_red_1h`:
   recreate it against the new `otel_traces` from the newest shipped
   definition if it is missing or inactive; then read its refresh settings
   and, if they are not the asynchronous cadence the shipped ALTERs set (a
   shipped CREATE starts the view as deferred manual), apply those ALTERs;
   then run its initial refresh to completion, synchronously one day partition
   per statement, oldest first. A run that stopped after a
   CREATE therefore still gets the ALTER and the refresh. RollupFreshness
   routes the views' reads to the raw table until they are fresh, as it
   already does.
6. **Cleanup.** Only after step 5 has completed for both views, drop every
   remaining `__0047` table; after the swaps they hold the old layouts.

A run over a warehouse where both canonical tables have the new layout, both
rollups are active with their shipped refresh settings and a completed
refresh, and no `__0047` table remains does nothing, so the step is
idempotent. If it fails, the operator re-runs the migrator. The fresh-install
path is the same steps over empty tables.

This standalone step replaces the originally requested rebuild through
`PartitionRebuild` extended for a derived column; with demo-only StarRocks
installations no live rebuild is needed. `PartitionRebuild` is unchanged
except that it leaves these two tables to this step.

**Replay semantics.** Step 2 derives in event-time order, so a trace's
earliest retained span creates its first row. Worked example, with `H` of
4 hours and a trace whose spans are stamped Monday 23:00 and Tuesday 02:00:
the replay derives Monday first and creates the row `(trace, Monday)` from
the 23:00 span; the 02:00 span lies in Monday's window, which ends Tuesday
04:00, so it joins that row. The result is one row
keyed by Monday, `span_count` 2, `timestamp` Tuesday 02:00. The live writer
can key the same trace differently when spans arrive out of order: if the
02:00 span is summarized first it creates `(trace, Tuesday)`, and the late
23:00 span then lies in Tuesday's window (from Monday 20:00) and joins that
row. The migration does not try to reproduce arrival order.

Spans and summary writes that arrive during the migration may be lost or
summarized late, a short gap in trace data that we accept for these demo
installations. After the release, SRQL reads the partitioned tables with the
`day` predicate; there is no dual read path.

## Alternatives considered

- **Moving day (`day = date_trunc('day', timestamp)`, insert-then-delete when
  a summary crosses midnight).** The first revision of this proposal.
  Dropped because each part of it fails. The cleanup was keyed to the
  candidate floor, so a move whose floor fell on the current day was skipped
  and left the old row until retention. A failed delete retried after the
  floor passed midnight stranded the duplicate. Copying mutable summaries
  during a rebuild could keep a pre-move key. The detail link's timestamp
  went stale when the row moved. The retention audit could not tell the
  move's `DELETE` from a retention `DELETE`. A fixed day removes the move and
  all of these with it.
- **Live rebuild with a cutover marker.** An earlier revision rebuilt the
  tables while serving, with catch-up passes, a visibility drain and a
  marker selecting the read and write targets. Dropped: every reviewed race
  in it came from keeping two tables live at once, and the only StarRocks
  installations are demo environments where a short gap is acceptable.
- **Count a span in every row whose window contains it.** Rejected: the
  older row goes stale when only the newer one is refreshed. Each span
  belongs to one row, the first-created row containing it.
- **Greatest-day ownership with retirement.** An earlier revision of this
  design gave a span to the row with the greatest containing day, retired a
  row left without a span at or after its day (`span_count = 0`) and
  re-homed its remaining spans in further passes. Rejected: rows could lose
  spans, and a crash between a retirement and its re-homing left spans
  without a row that a retry, whose candidate floor had moved on, never
  revisited.
- **Earliest-day ownership.** A later revision gave a span to the
  containing row with the earliest day. Rejected: a row created after
  another, on an earlier day, takes the spans of their overlapping windows,
  which needs only minutes of out-of-order arrival around midnight and
  leaves the other row stale. Ownership by creation order only ever adds
  spans to a row.
- **Partition on `date_trunc('day', timestamp)` with `timestamp` in the key.**
  Rejected: every late span would add a row instead of replacing one.
- **Partition on the root span's start day.** Rejected: a late root span
  replaces the earliest-span root and would change the key. The fixed day is
  assigned once and does not depend on which span is the root.
- **Copy the summary rows into the new table.** Rejected: rows change while
  they are copied. Re-deriving from spans is deterministic.
- **Raise a new row's day when a future-stamped span would break I2.**
  Rejected: the key would change after creation. A future-stamped span
  outside a row's window starts its own row, which keeps I2 without
  changing any key.
- **Defer future-stamped spans until the clock reaches them.** Rejected: an
  extra visibility policy the window bound does not need.
- **Extend `PartitionRebuild` for a derived `day` column.** Rejected for the
  one-shot step of Decision 7: summaries are re-derived, not copied, and
  demo-only installations need no live rebuild.
- **An SRQL `day:` filter for trace detail.** Rejected: CNPG has no `day`
  column. A time window derived from the day suffices, and the page matches
  the key on the returned rows.
- **Append-only (duplicate key) summaries with read-time deduplication.**
  Rejected: every list query would pay a latest-per-trace aggregation, the
  opposite of the goal.
- **Keep the table unpartitioned and rely on compaction and cache tuning.**
  Rejected: the first page would still depend on rowsets spanning the whole
  retention staying cached, and retention would remain a whole-table
  `DELETE`.

## Risks / Trade-offs

- **Trace gap at upgrade.** Writes during the migration may be lost or
  summarized late (Decision 7), and the StarRocks JSON:API summaries index
  is unavailable between deploy and the 0047 step completing.
- **Split traces.** A trace still emitting spans more than `H` past the end
  of its first row's day shows as two or more list entries, consistent with
  the reader bound. Frequency is measured from the rows.
- **Overlapping rows of one trace.** A row created after another, on an
  earlier day, owns only the spans the other does not, so both list
  entries stay correct; the trace shows twice, like a split trace.
- **Late arrivals.** A span ingested after the candidate floor has passed
  its timestamp does not update its row, as today.
- **Summaries expire before their last spans.** At the retention boundary a
  summary can expire up to about a day before some of its spans, which then
  open through the raw-span path (Decision 6).
- **Writer read cost.** A refresh recomputes each touched row from all the
  spans it owns instead of the candidate floor, a bloom-filtered read of two or
  three span partitions per touched trace.
- **Trace detail span lookup loses its short-key index.** Mitigated by the
  mandatory time bound and the bloom filter, and measured before rollout.
- **Migration cost.** One copy of the in-retention spans, one re-derivation
  of the summaries from them, and a rollup backfill, with peak storage about
  twice the in-retention trace data.

## Migration Plan

1. Ship 0047, the builder, the SRQL predicate, the
   trace detail change and the retention change in one release.
2. On upgrade the schema migrator runs the 0047 step once (Decision 7).
3. Measure on demo with cold data: page-1 rows read and latency, span
   high-water probe rows read, trace detail latency.

## Open Questions

- Bucket count for the partitioned summary table under 0039's right-sizing
  rule, from per-day summary volume.
