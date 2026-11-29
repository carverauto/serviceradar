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
succeeds.

0022 states the reason the summary table was left unpartitioned: "a summary's
timestamp is the newest span's and moves as late spans arrive, so a day
partition would split one trace across two rows." This design resolves that
tension by partitioning on a day that does not move.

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
- Goal: trace detail stays fast and always time-bounded.
- Goal: summary retention becomes partition expiry, not a `DELETE`.
- Goal: an upgrade that fails or is interrupted leaves every reader on a
  correct path.
- Non-goal: changing CNPG, the CNPG SRQL row shapes, or rollup semantics.
- Non-goal: data-cache sizing or disk placement on compute nodes.

## Terms and invariants

`H` is the late-span horizon: the candidate floor the writer already uses,
exposed as `TraceSummaries.horizon_seconds/0`. `S` is a small clock-skew
allowance, `TraceSummaries.clock_skew_seconds/0`, defined next to it. These
are the single definitions. SRQL and web-ng receive `H` from that module;
neither holds a literal.

A span is **visible to summarization** when its `timestamp` is at most
`now + S`. Later-stamped spans are deferred: every statement that selects or
aggregates spans for a summary (the writer, the backfill and the catch-up)
excludes them, and the writer picks them up once the clock passes them
(Decision 2). Spans from a host whose clock runs ahead therefore appear late
rather than wrong.

A row with day `D` covers the trace's visible spans in its **row window**
`W(D) = [D - H, D + 1 day + H)`. Every summary row's aggregates are computed
over exactly that set; this is the one source boundary shared by first
assignment, the backfill, the catch-up and every later refresh.

Every StarRocks summary row satisfies, with `day` a UTC midnight:

- **I1** `day <= timestamp`.
- **I2** `timestamp - H < day + 1 day`, that is `date(timestamp - H) <= day`.

I2 holds because `timestamp` is the newest span in `W(D)`. I1 holds because
the span the row was created from lies in `[D, D + 1 day)` and stays in
`W(D)`. Readers rely on nothing else.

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
`day` is assigned once, when the trace is first summarized: the UTC date of
the earliest visible span known at that moment. It never changes afterwards,
so a summary row never moves partition. Late spans upsert the row in place
under its existing `(trace_id, day)`, as they upsert on `trace_id` today.
There is no insert-then-delete and no window in which a trace shows twice or
not at all.

`day` is not recomputed from later spans. A late span stamped earlier than
the trace's earliest known span, but inside `W(D)`, joins the existing row's
aggregates and leaves its key alone.

The partitioned table is created under its own name,
`otel_trace_summaries_by_day`, beside the existing unpartitioned
`otel_trace_summaries`. Which of the two is read is selected by the cutover
marker (Decision 7), so no name ever changes meaning under a reader.

### Decision 2: The writer resolves the existing day and enforces the horizon

One SQL builder in `TraceSummaries` resolves and writes rows for every
producer: the writer, the backfill and the catch-up. Its input is a set of
**selected spans** per trace, all visible. The writer selects the spans
ingested in its window (`created_at` in `(from, to]`, `timestamp` at or
after the candidate floor) plus the deferred spans the clock has just passed
(`timestamp` in `(from + S, to + S]`). Windows are contiguous, so every
deferred span is selected once it becomes visible. The backfill selects one
event-time hour (Decision 7).

For each trace with selected spans:

1. Look up the trace's existing rows whose `W(D)` can contain a selected
   span: `day` from `date(<earliest selected> - H)` to
   `date(<newest selected> + H)`. That is two or three day partitions.
2. Each selected span goes to the greatest existing row whose `W(D)`
   contains it. A trace that already has a row within the horizon of a span
   therefore never gets a second key for it, whichever producer sees the
   span and whether it is stamped earlier or later than the row's other
   spans.
3. Selected spans that lie in no existing row's window start a new row with
   `day = date(e)`, where `e` is the earliest of them: the UTC date of the
   earliest visible span known at first summarization. An existing row with
   that day would contain `e` in its window, so the new key never collides
   with one.
4. Every row written has its aggregates recomputed over the trace's visible
   spans in `W(D)`.

A span later than `D + 1 day + H` therefore does not reattach to the older
partition. The trace gets a second row under the later day, which the list
shows as a separate entry. The builder counts each such split
(`[:serviceradar, :trace_summaries, :split]` telemetry). Such a trace runs
longer than a day past its first day; today's summary of it covers only the
spans inside the candidate floor, so no summary content is lost relative to
the current behavior. Where two rows' windows overlap, a span inside the
overlap counts in both rows' aggregates.

Before the cutover marker is complete the writer keeps the current upsert
(no `day`) into `otel_trace_summaries`; once it is complete, it writes
`otel_trace_summaries_by_day` through the builder above.

### Decision 3: Sort spans by time within a day; look up trace ids with a bloom filter

`otel_traces` keeps `PRIMARY KEY (trace_id, span_id, timestamp)` and
`PARTITION BY date_trunc('day', timestamp)`. It changes to
`ORDER BY (timestamp, trace_id)` and adds `"bloom_filter_columns" = "trace_id"`.

Time-bounded scans (`MAX(timestamp)` high-water probes, newest-first span
listings, the rollups' per-day refresh) then prune segments and pages by zone
map within the day. A trace detail span lookup is a partition-pruned,
hash-bucket-pruned scan of a short window filtered by the `trace_id` bloom
filter, which replaces the old leading-`trace_id` short key. Trace detail
always sends a time bound (Decision 5). The rebuild is measured before and
after on trace detail (see tasks).

### Decision 4: SRQL bounds `day` from the time window and the passed horizon

`summary_rows_sql` and `summary_stats_sql` in
`rust/srql/src/query/starrocks/traces.rs` add, whenever a time range
`[start, end]` on `timestamp` is present and the request carries the horizon:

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
(core's `SrqlRunner` and web-ng's SRQL client). It carries
`horizon_seconds()` only once the cutover marker is complete. With it, SRQL
reads `otel_trace_summaries_by_day` and adds the `day` predicate; without it,
SRQL reads `otel_trace_summaries` and produces the SQL generated today. The
same option therefore carries the horizon, the read target and the readiness
(Decision 7), and SRQL has no literal of its own.

`H` may be raised freely. Lowering it is only safe once every row written
under the larger value has expired, because such a row may violate I2 for the
smaller value; the `horizon_seconds/0` doc states this.

Span queries need no new predicate: `otel_traces` is partitioned on an
expression of `timestamp`, which StarRocks already prunes on.

### Decision 5: Trace detail is bounded by the fixed day and always sends a span window

The StarRocks summary row shape gains `day`. The CNPG shape is unchanged. The
traces list link carries `day` when the row has one. Because `day` never
changes, a link opened at any later time still names the row's key.

`TraceLive.Show` loads in this order:

1. With `day = D`: `in:otel_trace_summaries trace_id:"<id>"
   time:[D, D + 1 day + H]`, limited to the number of dates from
   `date(D - H)` through `date(D + 1 day + H)`. By I1 and I2 the row keyed
   `(trace_id, D)` lies in that window, and only rows whose day lies in that
   range can match it, so the limit returns all of them. The page takes the
   row whose `day` equals `D`, an exact key match; a neighbouring split row
   of the same trace is never taken in its place. Decision 4 turns the query
   into a lookup of at most three partitions.
2. On a miss (no row has `day = D`, for example because it expired), or with
   no `day` (shared or older links, the CNPG backend): the unbounded
   `in:otel_trace_summaries trace_id:"<id>" sort:timestamp:desc limit:1`,
   served by the `trace_id` bloom filter in every retained partition. For a
   split trace it returns the newest row.
3. The span query uses the window `derive_span_window/1` derives from the
   summary. When there is no summary, or the summary carries no usable times,
   it uses `[D, D + 1 day + H]` padded as today when `D` is known, otherwise
   the last day. A trace with spans and no summary is one the writer has not
   reached yet, so that window holds it. `derive_span_window/1` never
   returns a result that removes the time predicate.
4. With no spans in that window, the page renders the existing states: the
   summary's span-expired state when a summary was found, `:not_found`
   otherwise.

### Decision 6: Retention by partition count

`otel_trace_summaries` joins `otel_traces` under the `traces` dataset in
`ServiceRadar.Analytics.StarRocks.Retention`, so the stored retention setting
sets `partition_live_number` on both. The warehouse branch of the summary
`DELETE` (`TraceSummaries.prune/2` from `RefreshTraceSummariesWorker`) is
removed. No path issues a row-level `DELETE` against the StarRocks summary
table any more; nothing moves a row between partitions. On an existing
warehouse the legacy unpartitioned table goes unpruned for the hours until
the rebuild drops it, which costs only that much extra storage. The CNPG branch and
the CNPG `DataRetentionWorker` are unchanged.

### Decision 7: Rebuild by re-deriving; cut over on a durable marker

**Spans.** `otel_traces` is rebuilt by `PartitionRebuild` as today: its
partition column (`timestamp`) is unchanged and only its sort key differs, so
`spec/3` and the hour-bounded copy apply as they are. The trace rollups are
not `<table>_hourly`, so the generic discovery would never handle them.
`PartitionRebuild` gains an explicit owned-rollup list, and `otel_traces` owns
`traces_stats_5m` and `spans_red_1h`: both are dropped before the swap,
recreated after it from the newest shipped definitions and their refresh
ALTERs, force-refreshed, and checked with the RollupFreshness check before the
rebuild counts as done. Until then RollupFreshness reads an absent or lagging
view as stale and routes `rollup_stats` reads to the raw table, as it already
does.

**Summaries.** Summary rows are mutable, so they are re-derived from
`otel_traces`, never copied. `PartitionRebuild.spec/3` cannot express this: it
takes its slicing column from the table's `PARTITION BY` (`day` here, which
collapses hours into midnight buckets and does not exist on the old table) and
its catch-up is an anti-join on the key, which keeps a stale mutable row.
A dedicated `TraceSummaryRebuild`, run by `PartitionRebuild` after its other
tables, reuses its lock check and statement runner. Its slicing axis is
explicit: `otel_traces.timestamp`, hour by hour, which is the partition column
of both the old and new span tables. The summary partition key plays no part
in slicing. Every write goes through the Decision 2 builder, so the backfill
and the catch-up resolve existing keys exactly as the live writer does.

1. Record the start in the marker row (below). 0047 has created
   `otel_trace_summaries_by_day`; readers and the writer stay on
   `otel_trace_summaries` throughout steps 1 to 5.
2. Backfill, day by day ascending, one statement per event-time hour `h`: the
   spans of `h` that are visible are the selected spans. A trace whose row
   an earlier hour created is written into that row, including a late span
   stamped before the row's first span and inside its window; otherwise a new
   row gets `day = date(e)`. Progress is read back from the by-day table: a
   resumed backfill re-derives from the newest day present. Re-deriving an
   hour resolves the same keys and recomputes the same aggregates, so a
   resumed or repeated hour never adds a key.
3. Catch-up passes, with the writer still running on the legacy table: the
   builder over every span ingested since the recorded start, in the worker's
   bounded windows. Each pass starts where the previous one began, minus the
   worker's overlap, so the final pass is short.
4. Drain. The rebuild takes the writer's `trace_summaries` advisory lock in
   CNPG, so no refresh runs and the writer's watermark `W` holds. It then
   waits out the span stream-load maximum batch age plus a publish margin.
   `created_at` is stamped before a batch commits, so only after that wait is
   every span stamped at or before the drain's start, and so at or before
   `W`, committed and visible.
5. Final catch-up, still under the lock: the builder over spans ingested from
   the previous pass's start, minus the overlap, through `W`. The by-day
   table now holds everything the legacy table held at the drain.
6. Complete the marker, then release the lock. The writer resumes from `W`
   into `otel_trace_summaries_by_day`; re-processing spans already caught up
   resolves the same keys.
7. Drop the legacy `otel_trace_summaries` once the marker has been complete
   for longer than the marker cache's TTL, so no reader still holding the old
   answer queries a dropped table.

The marker is a row in a StarRocks table `serviceradar.layout_cutovers`
(`name`, `started_at`, `completed_at`) created by 0047, with name
`otel_trace_summaries`. `TraceSummaryRebuild` writes it. A fresh install runs
the same steps over an empty or near-empty `otel_traces`, so they finish on
first boot. The marker is read through one cached lookup,
`TraceSummaries.read_target/0`, which every StarRocks summary reader and the
writer use: SRQL through `srql_options/0` (Decision 4), and the direct
StarRocks readers of summaries (web-ng's trace stats and service filter, the
core warehouse readers) for their table name. A stale cache can only delay
the switch, never make it early.

Until the marker completes, `otel_trace_summaries`, the legacy unpartitioned
table, is the authoritative read target for SRQL row and stats readers and
every other summary reader, read without a `day` predicate and maintained by
the legacy writer until the drain. Only the completed marker selects the
partitioned table. Every step resumes from what the warehouse and the marker
hold, so an interrupted upgrade finishes on the next run, and until then
readers stay on the legacy table. The drain is the only time the legacy
table's summaries stop advancing.

The new CREATE statements are shipped as `0047_partition_trace_tables.sql`,
guarded like every other file there: they create `otel_trace_summaries_by_day`
and `layout_cutovers` beside the existing tables, and leave `otel_traces` to
the rebuild.

## Alternatives considered

- **Moving day (`day = date_trunc('day', timestamp)`, insert-then-delete when
  a summary crosses midnight).** The previous revision of this proposal.
  Dropped because each part of it fails. The cleanup was keyed to the
  candidate floor, so a move whose floor fell on the current day was skipped
  and left the old row until retention. A failed delete retried after the
  floor passed midnight stranded the duplicate. A live rebuild copying
  mutable summaries could keep a pre-move key and let an older row overwrite
  a newer one. The detail link's timestamp went stale when the row moved.
  The retention audit could not tell the move's `DELETE` from a retention
  `DELETE`. A fixed day removes the move and all of these with it.
- **Partition on `date_trunc('day', timestamp)` with `timestamp` in the key.**
  Rejected: every late span would add a row instead of replacing one.
- **Partition on the root span's start day.** Rejected: a late root span
  replaces the earliest-span root and would change the key. The fixed day is
  assigned once and does not depend on which span is the root.
- **Copy the summary rows into the new table.** Rejected: rows change while
  they are copied, and neither a recopy nor an anti-join on the key reconciles
  a mutable row. Re-deriving from spans is deterministic.
- **Rebuild beside the table and swap names.** Rejected: a swap changes what
  `otel_trace_summaries` means under every reader at once. Before the final
  catch-up the swapped-in table is behind the one it replaces, and an
  interruption leaves readers on it. A separate name selected by the marker
  keeps the legacy table authoritative until the copy is complete.
- **Raise a new row's day when a future-stamped span would break I2.**
  Rejected: the key would no longer be the date of the earliest span known
  at first summarization. Deferring spans beyond `now + S` keeps the
  definition exact.
- **An SRQL `day:` filter for trace detail.** Rejected: CNPG has no `day`
  column. A time window derived from the day works on both backends, and the
  page matches the key on the returned rows.
- **Append-only (duplicate key) summaries with read-time deduplication.**
  Rejected: every list query would pay a latest-per-trace aggregation, the
  opposite of the goal.
- **Keep the table unpartitioned and rely on compaction and cache tuning.**
  Rejected: the first page would still depend on rowsets spanning the whole
  retention staying cached, and retention would remain a whole-table
  `DELETE`.

## Risks / Trade-offs

- **Split traces.** A trace receiving spans more than `1 day + H` after its
  first day shows as two list entries. Rare, counted by telemetry, and
  consistent with the reader bound.
- **Clock-ahead hosts.** Spans stamped more than `S` in the future are not
  summarized until the clock reaches them, so they appear late.
- **Writer pause at cutover.** Summaries stop advancing for the drain: the
  stream-load batch age, a publish margin and the final catch-up. The
  watermark holds, so nothing is skipped.
- **Writer read cost.** A refresh recomputes each touched row over its whole
  window `W(D)` instead of the candidate floor, a bloom-filtered read of two
  or three span partitions per touched trace.
- **Trace detail span lookup loses its short-key index.** Mitigated by the
  mandatory time bound and the bloom filter, and measured before rollout.
- **Rebuild cost.** One copy of the in-retention spans, one re-derivation of
  the summaries from them, and a rollup backfill. Larger retentions take
  proportionally longer but stay hour-bounded.
- **Rollup interruption.** `traces_stats_5m` and `spans_red_1h` are absent
  or behind between the `otel_traces` swap and their verified refresh;
  RollupFreshness routes their reads to raw meanwhile.

## Migration Plan

1. Ship 0047, the `PartitionRebuild` owned-rollup list, `TraceSummaryRebuild`,
   the marker, the writer change and the SRQL predicate in one release. The
   writer and readers switch only on the marker, so the order in which pods
   roll does not matter.
2. On boot, `PartitionRebuild` rebuilds `otel_traces` and restores its
   rollups, then `TraceSummaryRebuild` re-derives the summaries and completes
   the marker.
3. Ship the retention change in the same release. Partition count applies on
   the next reconcile.
4. Measure on demo with cold data: page-1 rows read and latency, span
   high-water probe rows read, trace detail latency.

## Open Questions

- Bucket count for the partitioned summary table under 0039's right-sizing
  rule, from per-day summary volume.
