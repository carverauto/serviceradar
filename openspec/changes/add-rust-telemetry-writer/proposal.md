# Change: Replace the Elixir EventWriter with a Rust telemetry writer

Tracking issue: #7829.

## Why
EventWriter is the only path from JetStream to stored telemetry, and it cannot
reach the rates a large fleet produces. The target is 2,000,000 stored records
per second. The one measurement available (#7824, taken before #7831) puts a
log row at about 320 us of CPU, about 3,000 rows per second per core, so
1,000,000 log records per second would need about 320 cores of Broadway.
#7831 added a precheck that reduced the redaction part of that cost, but the
remaining per-row and structural costs still sit far below the target.

`hotpaths.md` lists the causes with file and line. They are structural:

- Each dataset has one batch process per replica, and all decode,
  normalization and encoding run in it.
- A replica runs one StarRocks load at a time for all datasets together, on a
  new connection each time.
- Each message is acknowledged with its own synchronous publish.
- The replica count is rendered by Helm into the limits, and a stopping
  replica's messages wait 120 s before another replica sees them.
- Processors read CNPG per row or per batch.
- Transient store failures no longer end a delivery in the Elixir EventWriter
  (#7823 was fixed by #7833), but a message given up after repeated failures
  is still ended with only a log line and no copy kept, which the writer's
  dead-letter stream closes.

Tuning Broadway would not reach the target and would be spent on code a
rewrite deletes. The owner chose the rewrite, for every dataset at once.

## What Changes
- **A standalone Rust service, `serviceradar-telemetry-writer`**, consumes
  every stream EventWriter reads today (`streams.md`). It is the one path
  from JetStream to the store for every signal: logs, traces, metrics, flows,
  events, SNMP traps, edge records and inventory snapshots. A new signal gets
  a transform in the writer, never a consumer of its own. It runs one worker per core
  with nothing shared on the record path, decodes straight into load buffers,
  coalesces loads per table, and acknowledges in batches after the store
  commits.
- **BREAKING:** the Elixir EventWriter pipelines, producer and processors are
  deleted in the release that ships the writer. Work lands dark behind a
  parity oracle first; the switch is one release with no runtime fallback.
- **Any number of replicas.** No coordinator, no leader and no replica count
  in configuration. A stopping replica hands its messages back at once.
  `EVENT_WRITER_WORKERS` is removed.
- **Ash-owned state stays in core.** The writer publishes typed state inputs
  to a new work-queue stream; core applies them. Alerts, device inventory,
  findings, episodes, the edge-record ledger and Dgraph keep one owner.
- **Edge records lose a hop.** Bulk contracts are stored in the pass that
  decodes them, not republished and decoded again.
- **No query on the record path.** Rules, attribution, OUI and flow lookups
  arrive as versioned snapshots that core publishes.
- **Rule matching in Rust.** This change takes over the router and the
  EventWriter tasks of `scale-alert-evaluation-pipeline` (its 2.2, 2.3, 2.5
  to 2.8, 6.3, 6.4 and the dead-letter copy of 6.5). The two changes switch in
  the same release.
- **Zen comes along.** The writer links `rust/zen-normalize`, which gains
  rule guards and native bundled mappings; the collectors get them too.
- **BREAKING:** records are stored as received. Write-path secret redaction
  is deleted. An optional read-time policy in SRQL, off by default, covers
  the UI, the JSON API and MCP.
- **No transient failure ends a delivery**, on any stream (carrying the fix
  #7833 landed for #7823), and a rejected record is isolated and kept in a
  dead-letter stream.
- **Fixes land in Elixir now** where they are correctness or deletion
  (a double-counted BGP upsert, a per-MAC query, redaction; #7823 already
  landed in #7833), and `carried-fixes.md` records what the writer must carry,
  starting with #7812, #7825, #7831 and #7833.
- **Gates that can fail**: per-pull-request transform floors, parity and
  fault injection; in-cluster replica-set and fleet-scale runs at 1,000,000
  and 2,000,000 records per second before every release cut.

## Impact
- Affected specs: `telemetry-writer` (new), `event-writer-placement` (all
  five requirements removed), `srql` (optional read-time redaction).
- Amended pending changes: `scale-alert-evaluation-pipeline` (tasks moved
  here), `accelerate-log-ingestion` (redaction wording removed; its Broadway
  against Rust comparison is decided).
- Ordering prerequisite: `scale-event-writer-across-core-replicas` must be
  archived first, because this change removes the requirements it adds.
- Affected code: new `rust/telemetry-writer`, `rust/jetstream-pull`,
  `rust/starrocks-load`, `rust/cnpg-copy`, `rust/rule-index`; changed
  `rust/zen-normalize`; in `serviceradar_core`, `event_writer/` is replaced
  by state owners and snapshot publishers, and `ConsumerReconciler` stays;
  `rust/srql`; Helm, Docker Compose and `serviceradar-control`;
  `buildbuddy.yaml`.
- Size: about 36,000 lines of Elixir ingestion code are replaced, roughly
  half ported and the rest reshaped into core owners. A rough guess is 40 to
  60 gated pull requests over three to five months.
- Operators: a new Deployment and NATS identity. At the target rate the
  writer is not the only cost: JetStream needs several streams per signal on
  NVMe, StarRocks needs more compute and buckets, and one year of default
  retention is about 1.2 to 2.5 PB. A small install gets one small pod.
- Security: secrets that devices or applications log are stored as sent
  unless an operator filters them with a collector rule. The read-time
  policy masks them for readers; it does not protect storage or backups.
- Not reproduced here: no load test was run for this proposal. The figures
  are from earlier measurements named in `hotpaths.md` and from arithmetic
  on them; the gates replace them with measurements.
