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

Warehouses that already hold trace data serve users. An upgrade must not
lose or delay their trace writes, block startup on a long copy, or take the
trace summary API away. This change therefore gives the partitioned layout
only to a new warehouse, through the 0022 DDL it is created from, and leaves
every existing warehouse on the existing layout, fully supported
(Decision 7). Moving those is a later online migration (Decision 8).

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
- Goal: on a warehouse that keeps the legacy layout, every trace reader and
  writer behaves exactly as before this change.
- Non-goal (this change): moving a warehouse that holds trace data onto the
  partitioned layout. That is Decision 8, future work.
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

One SQL builder in `TraceSummaries` writes every partitioned summary row,
for the live writer and for a future re-derivation (Decision 8) alike. Its
input is a set of
**selected spans** per trace. The writer selects, as today, the spans
ingested in its window (`created_at` in `(from, to]`) whose `timestamp` is
at or after the candidate floor, four hours plus a window slack before the
window's start (`from`). Every refresh chunk's window derives from the
committed watermark only: the first starts the 120-second replay overlap
before it, each later one where the previous ended, and the work gate, the
write and its post-write check all use that chunk's window and floor. The
slack (`TraceSummaries.window_slack_seconds/0`, 300 seconds) is the longest
chunk the worker cuts, so a chunk's floor is never later than the floor of
any earlier window whose ingest range the overlap reads again: that earlier
window started at most one chunk before this one's ingest range, and a span
committed after that window read its range but stamped inside its floor is
still inside the next run's floor. The worker's chunk length must not exceed
the slack; a unit test holds the two together. A successful run
commits its end as the watermark, so an idle warehouse advances and a
summarized span ages out of the window; a failed run commits nothing, so its
retry recomputes the same windows and floors and a span eligible in the
failed run stays eligible. The trailing probe uses the floor of the next
run's first window. With no watermark stored, the first partitioned run,
past the advisory lock and the refresh-interval check, stores the initial
one and ends, so no run writes from a moving clock; the legacy path keeps
staging's watermark read.
(The legacy writer keeps staging's rules: its floor four hours before the
window's end, its watermark the newest ingest time processed.)
A span that arrives later than that, stamped before the floor, is not
selected and does not update an existing row, exactly as today; it counts
in its row only when that row is next recomputed because of a selected span.
A re-derivation would select every span of one event-time day (Decision 8).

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

There is no write-then-check loop. The write takes the selected spans on
the dates read first and on the candidate floor's date, including any that
arrived on those dates since; one
bounds check after it re-reads the selected spans and fails the run if any
now lies outside the dates and the exact time range read (a span that
arrived in between), so the watermark holds even though the INSERT
succeeded and the next run, with the same floor, covers that span. The
watermark advances only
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

The same options carry the warehouse's layout, `trace_layout` = `legacy` or
`partitioned` (Decision 7). SRQL adds the `day` bound only for `partitioned`;
for `legacy` it generates the SQL it generates today. When core cannot read
the layout it sends `legacy`, whose SQL reads only columns both layouts have.

`H` is a code constant, not a setting, and is neither raised nor lowered on
its own: stored rows' ownership and windows were computed with it, and a
different `H` would reassign spans between existing rows and break I2 for
rows written under the old value. A change to `H` must ship with a
re-derivation of the partitioned summary table (the Decision 8 derive path);
the `horizon_seconds/0` doc states this.

Span queries need no new predicate: `otel_traces` is partitioned on an
expression of `timestamp`, which StarRocks already prunes on.

### Decision 5: StarRocks trace detail is bounded by the fixed day

The partitioned StarRocks summary row shape gains `day`. The CNPG and legacy
StarRocks shapes are unchanged. The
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
no time clause. On the legacy StarRocks layout it keeps today's StarRocks
behavior: rows carry no `day`, so the link carries none.

### Decision 6: Retention by partition count

On the partitioned layout `otel_trace_summaries` joins `otel_traces` under
the `traces` dataset in `ServiceRadar.Analytics.StarRocks.Retention`: the
applier sets `partition_live_number` on both, and
`RefreshTraceSummariesWorker` deletes nothing from the warehouse
(`TraceSummaries.expire/2` is a no-op there). No path issues a row-level
`DELETE` against the partitioned summary table; nothing moves a row between
partitions. On the legacy layout retention is unchanged: the applier sets
`otel_traces` only, and the worker's hourly `TraceSummaries.prune/2` deletes
summaries older than the retention. The applier asks `TraceLayout` on its
own connection each time it applies `traces`. The CNPG branch and the CNPG
`DataRetentionWorker` are unchanged.

A summary's partition is its fixed `day`, while its spans sit in the
partitions of their own timestamps, up to `1 day + H` later. At the retention
boundary a summary can therefore expire up to about a day before some of its
spans. Those spans have no live summary, and trace detail reaches them
through the raw-span path of Decision 5 step 3. This is accepted; no
ownership or retention rule extends the summary's life.

### Decision 7: The partitioned layout for new warehouses, from 0022; the legacy layout kept everywhere else

**Layout detection.** `ServiceRadar.Analytics.StarRocks.TraceLayout` is the
single source of truth. A warehouse is `partitioned` exactly when, in
`information_schema.tables_config`, `otel_trace_summaries` has the primary
key `(trace_id, day)` and `otel_traces` the sort key `(timestamp, trace_id)`;
it is `legacy` otherwise. There is no marker table that could disagree with
the tables, and nothing reads `information_schema.materialized_views`. When
Decision 8 moves a warehouse, the layout flips only when the second of its
two swaps completes; between them it is `legacy`, and the legacy summary
writer fails on the partitioned summary table rather than write to it.
`PartitionRebuild` never moves a warehouse onto the partitioned layout: it
rebuilds an existing warehouse's unpartitioned `otel_traces`, and finishes a
rebuild an earlier release left, onto the legacy layout 0022 shipped before,
and counts an `otel_traces` on the partitioned layout as current.

Each node caches the layout for one minute (`TraceLayout.current/0`) and
never caches an error; the node that swaps forgets its value at once, and a
read already under way when it forgets does not publish its result. Until
another node's minute passes it keeps the old layout, and every writer fails
closed rather than writing the wrong shape: the legacy summary `INSERT` names
neither `day` nor `created_at`, which the partitioned table requires
(`NOT NULL`, no default), and the partitioned builder reads `day`, which the
legacy table lacks. A failed run holds the worker's watermark, so the next
run writes those spans. A reader still on `legacy` sends SQL valid on both
layouts and can list a trace twice until the minute passes. The retention
applier reads the layout uncached on its own connection, and so does the
legacy summary expiry immediately before its
`DELETE`, which therefore never reaches a partitioned table.

**Every reader and writer branches on it.** On `legacy` each behaves exactly
as before this change:

| Path | `legacy` | `partitioned` |
| --- | --- | --- |
| `RefreshTraceSummariesWorker` via `TraceSummaries.upsert/4` | `upsert_sql/4`, one row per trace | the Decision 2 builder |
| Warehouse summary expiry, `TraceSummaries.expire/2` | `prune/2` `DELETE`, hourly | nothing (partition expiry) |
| Retention applier, dataset `traces` | `otel_traces` | `otel_traces` and `otel_trace_summaries` |
| JSON:API index (`TelemetryIndexRead`) | the table as is; `day` served null | newest matching row per trace; `day` served |
| SRQL (`TraceSummaries.srql_options/0`) | `trace_layout` = `legacy` | `trace_layout` = `partitioned`, `day` bound |
| Trace detail (Decision 5) | as before: no `day` | the fixed-day lookup |

`day` can be neither filtered nor sorted on through JSON:API on any backend.

**The fresh layout ships in 0022.** `priv/starrocks/0022_otel_traces.sql`
creates `otel_traces` sorted `(timestamp, trace_id)` with a `trace_id` bloom
filter, and `otel_trace_summaries` with the stored `day` and `created_at`,
keyed `(trace_id, day)` and partitioned by `day`, both `CREATE ... IF NOT
EXISTS`, and the two rollups over the span table. A new warehouse applies
0022 on its first start and is `partitioned` from then on: no swap, no copy,
no rollup rebuild, no data-dependent decision at startup. The later
migrations that touch these tables converge on them through the migrator's
existing skip rules: 0039's bucket rewrite of `otel_traces` finds every
partition at its two buckets, 0040 and 0041 drop and recreate the rollups
(over a near-empty span table), and 0041's `MODIFY COLUMN`s find the
columns already at their target type.

A warehouse that applied an earlier 0022 has it recorded and never runs it
again; `CREATE ... IF NOT EXISTS` would leave its tables alone even if it
did. It stays `legacy`, with no DDL and no copy, and `PartitionRebuild`
rebuilds its span table, where it still needs one, onto the legacy layout
only, so nothing at startup moves it. Only Decision 8 does. The migrator records 0022's new checksum and does
not validate it.

Every construct 0022 and the partitioned builder use runs on StarRocks
3.5.21, the Docker Compose image, as well as 4.x; no version gate is needed.

### Decision 8 (future work, not in this change): online migration of a warehouse with trace data

A later change moves a `legacy` warehouse with data onto the partitioned
layout without losing writes, stalling startup or taking the summary API
away. Sketch:

1. **Off the startup path.** A background job, not a schema migrator step,
   guarded by its own lock and resumable from what the warehouse holds.
2. **Throttled backfill.** Create the partitioned tables under temporary
   names. Copy in-retention spans an hour per statement, with a pause
   between statements and a bound on concurrent work, so foreground queries
   and ingestion keep their headroom. Derive partitioned summaries from the
   copied spans one event-time day at a time, ascending, with the
   Decision 2 builder. The legacy tables keep serving throughout.
3. **Catch-up.** Repeat bounded anti-join passes over the hours written
   since the backfill began until one pass carries less than a small
   threshold.
4. **Bounded writer pause.** Pause the span writer and the summary worker
   for seconds. JetStream retains span messages meanwhile, so nothing is
   lost. Run a final catch-up and re-derive the summaries of the days it
   touched.
5. **Atomic swap.** Swap the span table, then the summary table, which flips
   `TraceLayout`. Every node sees the new layout within its one-minute cache
   window, and writers fail closed until it does.
6. **Rollups.** Recreate `traces_stats_5m` and `spans_red_1h` on the new span
   table and let their scheduled refresh rebuild them; `RollupFreshness`
   routes reads to raw spans until they are fresh.
7. **Abort and retry.** If the final catch-up cannot finish within the pause
   bound, resume the writers without swapping and retry later. The legacy
   tables stay authoritative until the swap.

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
- **One-shot rebuild at upgrade.** The previous revision of this change
  rebuilt every warehouse at startup: copy all retained spans, re-derive all
  summaries, swap. Rejected: on a warehouse with data it blocks startup for
  the length of the copy, can lose or delay writes made during it, and
  leaves the summary API unavailable until it finishes. Decision 7 gives
  that cost to no one; Decision 8 moves such a warehouse online later.
- **A layout marker table or setting.** Rejected: a marker can disagree with
  the tables it describes. The summary table's primary key is the layout.
- **Live rebuild with a cutover marker.** An earlier revision rebuilt the
  tables while serving, with catch-up passes, a visibility drain and a
  marker selecting the read and write targets. Dropped for this change:
  every reviewed race in it came from keeping two tables live at once.
  Decision 8 keeps one live table until a single atomic swap.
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
- **Extend `PartitionRebuild` for a derived `day` column.** Rejected:
  summaries are re-derived, not copied, and its copy runs on the startup
  path.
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

- **Two layouts in the field.** Warehouses with data stay `legacy` until
  Decision 8 ships, so the legacy paths stay supported and tested, and the
  partitioned layout's read gains reach only warehouses created with this
  release.
- **Layout cache window.** A node may act on the old layout for up to a
  minute after a swap. Writers fail closed and retry; a reader can list a
  trace twice until the minute passes (Decision 7).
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
- **Upgrade cost.** None: an existing warehouse is not touched, and a new
  one is created partitioned.
- **Existing empty warehouses stay legacy.** A warehouse that applied an
  earlier 0022 but never received a span keeps the legacy layout until
  Decision 8, like any other existing warehouse.

## Migration Plan

1. Ship the partitioned 0022, `TraceLayout`, the layout-branching builder,
   retention and JSON:API index, together with the readers change (the SRQL
   `day` predicate keyed on `trace_layout`, and trace detail's exact-day
   lookup). The two changes ship in the same release, and no release is cut
   between them: a new warehouse on the partitioned layout needs both.
2. On upgrade an existing warehouse is unchanged; a new one is created on the
   partitioned layout (Decision 7).
3. Measure on a warehouse created on the partitioned layout with cold data:
   page-1 rows read and latency, span high-water probe rows read, trace
   detail latency.
4. Decision 8 later moves warehouses with data.

## Open Questions

- Bucket count for the partitioned summary table under 0039's right-sizing
  rule, from per-day summary volume.
