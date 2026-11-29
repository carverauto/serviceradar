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

- Goal: the traces list's first page reads today's summary partition plus at
  most the bordering one. It does not read compacted rowsets spanning the
  whole retention.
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
exposed as `TraceSummaries.horizon_seconds/0`. It is the single definition.
SRQL and web-ng receive it from that function; neither holds a literal.

Every StarRocks summary row satisfies, with `day` a UTC midnight:

- **I1** `day <= timestamp`.
- **I2** `timestamp - H < day + 1 day`, that is `date(timestamp - H) <= day`.

The writer is the only producer of rows after cutover, and the rebuild
before it; both enforce I1 and I2 (Decisions 2 and 7). Readers rely on
nothing else.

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
the earliest span known at that moment. It never changes afterwards, so a
summary row never moves partition. Late spans upsert the row in place under
its existing `(trace_id, day)`, as they upsert on `trace_id` today. There is
no insert-then-delete and no window in which a trace shows twice or not at
all.

`day` is not recomputed from later spans. A late span stamped earlier than
the trace's earliest known span does not move the row to an earlier day; I1
still holds because `timestamp` never decreases (the newest candidate span is
at least the previous newest, or at least the candidate floor when the
previous newest has aged below it).

### Decision 2: The writer resolves the existing day and enforces the horizon

For each trace in a run, `TraceSummaries.upsert/4` computes the run's summary
(newest span `n`, earliest candidate span `e`) as today, then:

1. Looks up the trace's existing rows with `trace_id IN (<run's traces>)
   AND day >= date_trunc('day', <candidate floor> - H)`. A row older than that
   bound cannot be eligible (step 2), so the lookup touches at most the
   partitions of the last two or three days.
2. A row with `day = D` is eligible when `date(n - H) <= D`, the condition
   that keeps I2 true after the upsert. The writer upserts into the greatest
   eligible `(trace_id, D)`.
3. With no eligible row, it inserts a new row with `day = date(e)`. If spans
   stamped after the run's window end would make `date(n - H) > date(e)`, the
   day is raised to `date(n - H)` so I2 holds. A new row's day is always later
   than any ineligible existing row's, so it never collides with one.

A span later than the horizon relative to its trace's existing summary
therefore does not reattach to the older partition. The trace gets a second
row under the later day, which the list shows as a separate entry. The writer
counts each such split (`[:serviceradar, :trace_summaries, :split]`
telemetry). Such a trace runs longer than `1 day + H` past its first day;
today's summary of it already covers only the spans inside the candidate
floor, so no summary content is lost relative to the current behavior.

The writer refuses to run (`{:error, :trace_summary_cutover_pending}`, the
watermark does not advance) when the live table is day-partitioned but the
cutover marker of Decision 7 is not complete, and uses the current upsert
(no `day`) while the live table is the old unpartitioned one.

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
`time:last_24h` with `H` of a few hours this reads yesterday's and today's
partitions, and a newest-first page reads today's first.

The horizon is passed in the translate request. Core builds that option in
one place, `TraceSummaries.srql_options/0`, used by both translate entry points
(core's `SrqlRunner` and web-ng's SRQL client). It carries
`horizon_seconds()` only once the cutover marker is complete; without it SRQL
adds no `day` predicate. The same option therefore carries the horizon and the
readiness (Decision 7), and SRQL has no literal of its own. A request with a
time range and no horizon produces the SQL generated today.

`H` may be raised freely. Lowering it is only safe once every row written
under the larger value has expired, because such a row may violate I2 for the
smaller value; the `horizon_seconds/0` doc states this.

Span queries need no new predicate: `otel_traces` is partitioned on an
expression of `timestamp`, which StarRocks already prunes on.

### Decision 5: Trace detail is bounded by the fixed day and always sends a span window

The StarRocks summary row shape gains `day`. The CNPG shape is unchanged. The
traces list link carries `day` when the row has one. Because `day` never
changes, a link opened at any later time still names the row's partition.

`TraceLive.Show` loads in this order:

1. With `day = D`: `in:otel_trace_summaries trace_id:"<id>"
   time:[D, D + 1 day + H] sort:timestamp:desc limit:1`. By I1 and I2 the
   row lies in that window, and Decision 4 turns it into a lookup of at most
   three partitions. This query works on both backends.
2. On a miss, or with no `day` (shared or older links, the CNPG backend): the
   unbounded `in:otel_trace_summaries trace_id:"<id>" sort:timestamp:desc
   limit:1`, served by the `trace_id` bloom filter in every retained
   partition. For a split trace it returns the newest row.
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
warehouse the old unpartitioned table goes unpruned for the hours until the
rebuild drops it, which costs only that much extra storage. The CNPG branch and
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
tables, reuses its lock check, statement runner, retargeted CREATE and swap.
Its slicing axis is explicit: `otel_traces.timestamp`, hour by hour, which is
the partition column of both the old and new span tables. The summary
partition key plays no part in slicing.

1. Create `otel_trace_summaries__rebuild` from 0047 and record the start in the
   marker row (below).
2. Backfill, day by day ascending, one statement per event-time hour `h`:
   every trace whose earliest span lies in `h`, summarized over its spans in
   `[date(h), date(h) + 1 day + H)`, with `day = date(h)`. These rows satisfy
   I1 and I2 and get the key the live writer assigns. Spans of a trace beyond
   that window are not backfilled; if the trace is still active, the writer
   summarizes them as a split row after cutover. Progress is read back
   from the copy: a resumed backfill re-derives from the newest day present,
   and re-deriving an hour rewrites the same `(trace_id, day)` rows.
3. Pre-swap catch-up: run the writer's day-form upsert (Decision 2) into the
   copy over every span ingested since the recorded start, in the worker's
   bounded windows. It resolves existing days, so it never creates a second
   key for a trace the backfill already has.
4. Swap. From here the writer refuses to run (Decision 2) and its watermark
   holds.
5. Post-swap catch-up: the same upsert into the live table over spans
   ingested since step 3 began. Nothing else writes the table during it.
6. Drop the old table and complete the marker. The writer resumes from its
   held watermark in day form.

The marker is a row in a StarRocks table `serviceradar.layout_cutovers`
(`name`, `started_at`, `completed_at`) created by 0047, with name
`otel_trace_summaries`. `TraceSummaryRebuild` writes it. On a fresh
install, where 0047 creates the table partitioned, the first run finds no old
table and completes the marker directly. It is read through one cached
lookup used by the writer (Decision 2) and by `TraceSummaries.srql_options/0`
(Decision 4). A stale cache can only delay the switch, never make it early.

Until the marker completes, SRQL row and stats readers stay on the current
read path: the table under its current name with no `day` predicate. Before
the swap that is the old unpartitioned table, fully maintained by the old
writer. Between the swap and completion it is the re-derived table, read
without the predicate, which is correct and at most as stale as the pre-swap
catch-up. Every step resumes from what the warehouse and the marker hold, so
an interrupted upgrade finishes on the next run and a failed one stays on the
current read path.

The new CREATE statements are shipped as `0047_partition_trace_tables.sql`,
guarded like every other file there: fresh installs get the new layout, and
existing tables are left to the rebuild.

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
- **An SRQL `day:` filter for trace detail.** Rejected: CNPG has no `day`
  column. A time window derived from the day works on both backends.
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
- **Writer pause at cutover.** Summaries stop advancing between the swap and
  marker completion, for the length of the post-swap catch-up. The watermark
  holds, so nothing is skipped.
- **Trace detail span lookup loses its short-key index.** Mitigated by the
  mandatory time bound and the bloom filter, and measured before rollout.
- **Rebuild cost.** One copy of the in-retention spans, one re-derivation of
  the summaries from them, and a rollup backfill. Larger retentions take
  proportionally longer but stay hour-bounded.
- **Rollup interruption.** `traces_stats_5m` and `spans_red_1h` are absent
  or behind between swap and verified refresh; RollupFreshness routes their
  reads to raw meanwhile.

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
