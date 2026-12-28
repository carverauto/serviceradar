# Design: a Rust telemetry writer for every EventWriter stream

## Context

EventWriter is the only path from JetStream to stored telemetry. It is a set
of Broadway pipelines inside `serviceradar-core`. `hotpaths.md` lists where
its time goes; the short form is that the limits are structural:

- one batch process per dataset per replica does all decode and encode work;
- one StarRocks load at a time per replica, for all datasets together;
- one synchronous publish per acknowledgement;
- a replica count baked into Helm, and no hand-back when a replica stops;
- processors that read CNPG per row or per batch;
- transient store failures no longer end a delivery in the Elixir EventWriter
  (#7823 was fixed by #7833), but a message given up after repeated failures
  is still ended without a copy, which the writer's dead-letter stream closes.

The owner's direction of 2026-12-25:

1. The target is 2,000,000 stored records per second, counted in records,
   not JetStream messages.
2. EventWriter moves out of Elixir into a standalone Rust service.
3. Every dataset is in scope and they switch together, not one at a time.
4. This change takes over the EventWriter half of
   `scale-alert-evaluation-pipeline` (its tasks 6.3, 6.4, the dead-letter
   copy of 6.5 and the router).
5. Records are not redacted on the write path. Redaction and filtering are an
   optional policy at the API.
6. Fixes that land in the Elixir EventWriter before the switch are carried
   into the writer (`carried-fixes.md`).

Standing decisions that still apply: all telemetry goes through JetStream
first; exactly one telemetry backend is active; CNPG stays a complete
telemetry backend for installs without StarRocks; runtime settings live in
CNPG with code defaults, never in Helm alone; backpressure is lag, never
loss; data is never truncated; a removed path is deleted, not kept beside
its replacement; the deployment is single-tenant.

## Goals / Non-Goals

Goals:

- 2,000,000 stored records/s sustained on the reference topology (D15), with
  no loss, no duplicate rows and bounded lag, proven by a gate that can fail.
- One ingestion service for every stream, scaled by replica count alone.
- No query to CNPG or core on the record path.
- A small install pays almost nothing: one small pod, near-zero idle CPU.
- A store outage or overload of any length loses nothing.

Non-Goals:

- Rewriting the rules Ash resources enforce (device identity, alert
  lifecycle, findings, sweep and mapper projection) in Rust. That state stays
  in core (D2).
- The collectors' receive and publish paths. They belong to
  `accelerate-log-ingestion`, `refactor-collectors-onto-shared-ingest-pipeline`
  and `scale-alert-evaluation-pipeline` task 6.6.
- The JetStream stream layout. `scale-alert-evaluation-pipeline` tasks 6.1
  and 6.2 and `partition-log-ingestion` own it; the writer consumes whatever
  layout they define.
- Alert evaluation itself. The block owners of
  `scale-alert-evaluation-pipeline` stay as designed, in core.
- A second telemetry store, or any path that skips JetStream.

## Architecture

```
 collectors / gateways / agents
   | batched publish
   v
 JetStream source streams (layout owned by scale-alert-evaluation-pipeline)
   | pull, large batches, per-core subscriptions
   v
 serviceradar-telemetry-writer  (Rust, N replicas, one worker per core)
   decode -> normalize (Zen only where no collector did) -> attribute
     |-- store : per-table coalescer -> StarRocks Stream Load | CNPG COPY --+
     |-- route : compiled rule index -> alert candidates ------------------+
     |-- state : state inputs for core owners ------------------------------+
     |-- notify: one small notification per flush                          |
     +-- acknowledge the source only after store, route and state succeed <-+
   v                                   v
 StarRocks or CNPG telemetry      JetStream: candidate streams, STATE_V1
                                       |
                                       v
                                  serviceradar-core
                                    alert block owners (unchanged design)
                                    state owners: edge records, inventory,
                                    findings, episodes, catalog, facts
```

Core keeps three ingestion duties and loses the rest:

1. The coordinator still creates, reconciles and deletes every stream and
   durable (`ConsumerReconciler`), and reports lag and stream health.
2. Core publishes what the writer reads: settings, the rule index, Zen
   bundles and lookup snapshots.
3. Core state owners apply state inputs through Ash.

## Decisions

### D1: One Rust service consumes every stream; Broadway is deleted

`serviceradar-telemetry-writer` is the only consumer of every stream in
`streams.md`. The release that ships it removes `EventWriter.Pipeline`,
`Producer`, every processor under `event_writer/processors/` and the
StarRocks and CNPG write paths they use from core.

The writer is the one path from JetStream to the store for every signal:
logs, traces, metrics, flows, events, SNMP traps, edge records and inventory
snapshots. A new signal gets a transform in the writer, never a consumer of
its own.

Durable names, stream metadata (including the `serviceradar.owner` value
`event-writer`) and existing metric subjects such as
`metrics.event_writer.warehouse` keep their names, so cursors and dashboards
carry over. Where a pending spec says EventWriter for consuming, storing or
routing telemetry, it means this service.

Development is incremental and dark: crates and transforms merge behind the
parity oracle (D14) and run only in CI and in disposable namespaces. The
switch is one release.

Alternatives considered:

- **Bulk datasets only** (logs, metrics, OTel, flows), leaving the rest in
  Broadway. About a third of the work. Rejected by the owner: two ingestion
  implementations would remain, and the edge-record route, which carries all
  agent telemetry, would keep its double hop (D12).
- **Tune Broadway in place.** Batch concurrency, a coalescer and pooled
  connections would lift a replica to roughly tens of thousands of rows per
  second. Arithmetic from the one measurement available (#7824, about 320 us
  per log row, measured before #7831 reduced the redaction part): 1,000,000
  log records/s was about 320 cores, and about half that even with redaction
  removed completely. It does not reach the target and it spends the work on
  code this change deletes.
- **A Rust NIF inside core.** Keeps the single producer process, core's
  shared CPU limit and the replica coupling, and a NIF fault takes core down.

### D2: State that Ash owns stays in core, fed by state inputs

The writer owns a table when it is append-only telemetry: rows keyed by time
or by a deterministic id, stored in StarRocks when StarRocks is enabled.
Everything else stays with core: anything read-modify-write, anything an Ash
resource owns, anything in Dgraph.

For that state the writer publishes a **state input** and core applies it:

- A state input is a protobuf message, `serviceradar.writer.v1.StateInput`:
  family, contract version, idempotency key, block, source position, and a
  typed payload that is already decoded and validated. It never carries a
  field core must re-parse from text.
- State inputs go to `STATE_V1`, a JetStream work-queue stream, R3,
  DiscardNew, on subjects `state.v1.<family>.b<block>`. A full stream refuses
  the publish; the writer retries in place and does not acknowledge the
  source, so a slow owner shows up as lag on the source stream.
- The writer acknowledges a source message only after its rows are stored
  and every candidate and state input derived from it has a PubAck. This is
  the "storage and routing complete before acknowledgement" rule of
  `scale-alert-evaluation-pipeline`, extended to state inputs.
- An owner is idempotent by the idempotency key. Where the processor needs
  one writer today (`streams.md`, last section), the owner takes the fenced
  block leases of `scale-alert-evaluation-pipeline` D3 and consumes the
  blocks it holds, so per-key order holds and the work spreads over replicas.
- Families whose inputs commute (service catalog, SNMP facts, interface
  observations, interface cache) share one durable across replicas.
- Small, frequent inputs are coalesced before publish: the writer keeps a
  per-worker seen-set for the service catalog and the interface cache, as
  `ServiceCatalogCache` does today, and publishes only what is new.

LiveView notifications. Processors broadcast on Phoenix PubSub today. The
writer cannot. It publishes one small message per flush on
`notify.v1.<dataset>` (plain NATS, not JetStream: a lost notification costs
one refresh), and core relays it to the existing PubSub topics. No LiveView
changes.

Alternatives considered:

- **The writer writes Ash-owned tables itself.** Rejected. It would
  reimplement device identity, alert lifecycle, findings and sweep rules
  outside Ash and add a writer to tables whose writers this repository
  already struggles to enumerate (AGENTS.md, "find every writer").
- **Core consumes those source streams directly, as now.** Rejected by D1:
  it keeps a Broadway pipeline, a second decode path and a second retry and
  dead-letter implementation.

The cost of D2 is one extra JetStream hop for state-bearing records. They
are the low-rate families; the bulk families have no hop, and the edge-record
bulk contracts lose a hop they have today (D12).

An event that a core owner emits (an analytics lifecycle event, a Trivy
finding transition) goes through JetStream first: the owner publishes it on
an `events.` subject after its own commit, and the writer stores and routes
it like any other event.

Four families have protocols too intricate to restate here from a partial
reading: exposure delivery (bucket locks on a dedicated session, a delivery
journal, replay of an unfinished batch), analytics lifecycle (episodes and
transitions committed with their lifecycle event rows), Trivy promotion
(core's owner keeps `trivy_reports`, `trivy_findings` and the last promoted
digest, decides each finding transition, publishes its event, creates the
priority `Alert` for a Critical transition as `AlertGenerator` does today,
and records the new digest only after that event has a PubAck and, for a
Critical transition, the alert exists) and edge records (D12).
Task 0.6 writes each owner protocol down, with its invariants and a
fault-injection case per invariant, before any of that code is written.

### D3: One worker per core, sharing nothing

Each replica starts one worker per available core. A worker is a
single-threaded async runtime that owns its NATS connection, its pull
subscriptions, its decode buffers, its coalescers and its store connections.
Nothing on the record path takes a lock or crosses a thread.

- State shared across workers is read-only: settings and snapshots, swapped
  atomically when a new version is validated (D8).
- Every transform is sans-I/O: a pure function from message bytes, headers
  and snapshots to encoded rows, candidates and state inputs. It runs in a
  unit test, a property test, the parity oracle and a Criterion benchmark
  without NATS or a store.
- Buffers are reused per worker. Rows are encoded straight into the load
  body; there is no per-row intermediate map.
- io_uring is not assumed. The writer's I/O is a few long-lived TCP
  connections, and CPU is the cost. It can be compared later behind the same
  sans-I/O core.

The workspace already carries what this needs (`async-nats`, `prost`,
`hyper`, `tokio-postgres`, `regex`, `zen-engine`), so no new dependency is
expected for the core path.

### D4: Consumption and acknowledgement

- **Pull shape.** Long-poll pulls with an expiry and idle heartbeats, sized
  by free buffer bytes as well as message count. A pull ends on the server's
  status, on its batch being complete, or on its expiry. A pull that returned
  fewer messages than it asked for is settled, not left outstanding (the
  partial-pull stall fixed in #7812).
- **In-flight budget.** `max_ack_pending` comes from settings and is sized
  from the coalescing window. It is not derived from a replica count; no
  replica count is configured anywhere.
- **Short `ack_wait` with progress.** While a message waits for its flush
  the worker sends in-progress acknowledgements. `ack_wait` can then be
  short, so messages held by a crashed replica are redelivered quickly, and
  a long store outage does not redeliver work that is still held.
- **Acknowledgements are batched.** A flush acknowledges its messages in one
  buffered write. On a block durable consumed in order by one worker, one
  cumulative acknowledgement covers the flush where that durable's
  acknowledgement policy allows it.
- **Unordered streams** are bound by every worker of every replica through
  one shared durable. JetStream gives each message to one worker.
- **Ordered streams** (the alert-feeding source blocks of
  `scale-alert-evaluation-pipeline` D10) are consumed through the block's own
  durable by the one worker that holds the block's lease
  (`telemetry_block_leases`). A new holder processes the block's
  unacknowledged messages in stream order before newer ones.
- **Topology.** The writer never creates, updates or deletes a stream or a
  durable. It binds what core's coordinator reconciled and retries with
  backoff until a durable exists. Its NATS identity has no permission to do
  more.

### D5: Coalesced, admission-controlled store

Per worker and per table:

1. Rows are appended to the table's load body as they are encoded.
2. The body is flushed when it reaches the row, byte or age setting.
3. A flush is one load. Its label is a hash of the body bytes, computed as
   they are written, so a retry sends the same bytes under the same label.
4. The messages that contributed are acknowledged when every load that
   holds their rows has committed. A message whose rows span two tables
   (OTel metrics, a log with a promotion) waits for both.

StarRocks:

- Connections are kept alive, to the FE and to each redirect target.
  `Expect: 100-continue` is kept, so a redirected body is sent once.
- The body is streamed from the worker's buffer.
- JSON and CSV bodies are measured against each other, with nulls, empty
  strings, Unicode, multi-line text and nested attributes in the parity
  fixtures. Body compression and merge commit are measured too, each only if
  the pinned StarRocks release documents it for Stream Load. Nothing is
  selected without a measurement.
- "Label already exists" and an unanswered load are resolved by reading the
  load state, as today.
- The writer's own StarRocks sessions (load state, the version reads of D8)
  use a resource group of their own, so a heavy background query cannot
  starve them. Resource groups are assigned to SQL sessions today
  (`Workload`); whether a Stream Load can be placed in one on the pinned
  release is checked with the other load options, and nothing is assumed.

Admission follows the store, not a setting divided by replicas. Each worker
has a per-dataset load concurrency that rises by one after a run of
successes and halves on an overload response (`too many versions`, memory
limit, timeout). The settings give the bounds. A dataset's loads never wait
behind another dataset's.

CNPG, when StarRocks is disabled:

- Binary `COPY`, in one transaction, which also works through PgBouncer in
  transaction mode. Rows already present because of a redelivery are
  ignored, by copying into a staging table and inserting with `ON CONFLICT
  DO NOTHING`. Whether the staging step always runs, or only after a direct
  `COPY` reports a duplicate, is measured: temporary tables cost catalog
  churn.
- The writer's database role can write telemetry tables and nothing else.
- Flows, flow attribution and exposure have no CNPG path. Without StarRocks
  the writer acknowledges flows, flow-attribution observations and versioned
  flow-attribution updates (`events.flow.attribution`) without storing them,
  and counts them. It does not bind or consume the exposure streams
  (`EXPOSURE_TRANSITIONS`, `EXPOSURE_DIMENSIONS`, `EXPOSURE_RECOVERY`), and
  core's reconciler does not create their durables, exactly as
  `EventWriter.Config.load_non_flow_streams/1` excludes them today.

### D6: Routing through the compiled rule index

This is `scale-alert-evaluation-pipeline` D1 and D8, implemented in the
writer.

- Core publishes the active rule set (stateful event, metric and log rules,
  and promotion rules) as a versioned, immutable snapshot of rule revisions
  (D8). A rule change publishes a new version; there is no TTL refresh.
- `rust/rule-index` compiles that snapshot into the index (subject trie,
  equality buckets, severity floors, catch-all) and matches a record in
  O(trie depth + candidate rules). Compiling and matching live in one crate,
  so the meaning of a rule is defined once. The predicate semantics are
  those of `StatefulAlertEngine.RuleMatcher`, proven by the golden traces of
  `scale-alert-evaluation-pipeline` task 1.1.
- There is one implementation. Where core still needs to match (the rule
  builder's preview), it calls the same crate through a NIF, the way
  `zen-normalize` is shared today. The Elixir matcher is deleted.
- For each candidate rule the writer stamps the group key, the metric
  violation increment and the recovery-match flag, and publishes
  `serviceradar.alerts.v1.Candidate` pipelined across keys and serially
  within a key, retrying a refused publish in place.
- The seasonal disposition is read at route time, uncached, as that design
  requires. It is the one read the writer makes against CNPG on a record
  path, and it happens only for records that already matched an anomaly-open
  rule.
- A promotion is stored by the writer as an `events` row and routed through
  the rule index like any other event. When the promotion rule's alert
  setting is on (true, a map, or omitted with `severity_id` at High or above,
  the condition `LogPromotion` applies today), the writer also publishes a
  state input of the promotion-alert family to `STATE_V1`, carrying the
  promotion rule id, the event id, the alert configuration and the event
  fields the alert needs. Core's owner for that family creates the `Alert`
  through `AlertGenerator`, idempotent by the fire key UUIDv5(promotion rule
  id, event id) with insert-if-absent (`scale-alert-evaluation-pipeline` task
  4.8). The source log is acknowledged only after that state input has a
  PubAck (D2). A promotion alert is not a candidate.

Because the writer emits candidates and nothing else consumes them, this
change and `scale-alert-evaluation-pipeline` sections 1 to 5 switch in the
same release (D14). Building that router in Elixir first and replacing it
would be work written to be deleted.

### D7: Zen

`rust/zen-normalize` is already the engine the log collector and core's NIF
share. The writer links it and calls `RuleSet::normalize` on values it
decoded itself, so there is no JSON text round trip and no global mutex.

It runs only where no collector normalized the record. After
`refactor-collectors-onto-shared-ingest-pipeline` that is `logs.internal.*`
and any subject still in its overlap release.

Moving rule evaluation does not make it cheaper (`hotpaths.md` section 6).
Three changes in `zen-normalize` do, and the collectors get them too:

1. A rule may declare a guard, a cheap test on the record (a field exists, a
   prefix, a substring). A rule whose guard is false is not evaluated. The
   bundled rules ship with guards.
2. A rule document that is an identity mapping (`passthrough`) is recognized
   when the set is compiled and costs nothing per record.
3. A bundled rule that is a pure field mapping gets a native implementation,
   used only while the active document's digest equals the bundled one. An
   edited rule falls back to the engine. Each native rule is property-tested
   against the engine's output.

### D8: Lookups arrive as snapshots

No transform queries CNPG, StarRocks or core per record. What transforms
need, core publishes:

| Snapshot | Replaces |
|---|---|
| Rule set (compiled by `rust/rule-index`) | 5 s TTL reads of event, metric and promotion rules |
| Zen rule bundle | the NIF's per-call rule copy |
| Device attribution (addresses, agents, interface indexes, plugin assignments); resolves a device by confirmed source address and network partition (overlapping address space, not a tenant) | per-batch reads in `Metrics` and `FalcoEvents`. Trivy workload correlation stays in Core (`TrivyOwner.ReportRows`). |
| OUI table | one query per MAC per flow row |
| Flow application rules | one Ash read per flow batch |
| Provider, prefix-tag and geo tries | the trie NIF and its SQL fallback |
| AXIS event rules, MQTT device attribution | cached reads |
| Edge output grants and revocations | per-record reads (D12) |
| Settings | Helm values and environment |

- Small snapshots live in a NATS key-value bucket, large ones in the object
  store, each under a manifest that names a version and a content digest.
- The writer loads a snapshot, verifies the digest, builds the in-memory
  form off the record path and swaps it in. It keeps the last good version
  when an update is invalid or unavailable, and reports the version and age
  of every snapshot in health.
- A replica is not ready until it has a valid first copy of every snapshot
  its enabled datasets require.
- Two reads remain on the ingestion path, and both are named so that no
  third appears unnoticed. The seasonal disposition is read at route time
  (D6). A dataset whose protocol needs the stored version or fence (versioned
  flow-attribution updates, exposure lifecycle) reads it at most once per
  flush; where the pinned StarRocks release can apply the version condition
  itself for a partial update, that read is dropped.
- A snapshot is at most a few seconds behind CNPG. Reads today are either
  per batch or cached for 5 s, so attribution is not made staler. Grants and
  revocations are the exception with a security meaning; D12 covers them.

### D9: StarRocks tables sized for write parallelism

The telemetry tables are primary-key tables with one to four buckets per
daily partition. That was set to hold the tablet count down, and it means a
day's writes land on one to four tablets.

- Bucket count per dataset becomes a setting applied to partitions created
  from then on. Existing partitions are not rewritten.
- The load gate (D15) measures rows per second per tablet and the load size
  at which `too many versions` appears, and sets the defaults per size
  profile. A small install keeps today's counts.
- Tables stay primary-key, because redelivery then rewrites the same row. If
  the gate shows the primary-key index is the limit for logs or flows, the
  alternative is a duplicate-key table with idempotency by load label. That
  is an open question, not a decision.

### D10: No redaction on the write path

`Logs` redacts every stored string today. In the #7824 measurement (taken
before #7831 added a precheck that reduced the redaction part) it was more
than half of the cost of a log row; it still walks every log row, changes
what was received, and the web UI redacts again at display time.

- The writer stores records as received.
- Redaction and filtering become an optional read-time policy at the API:
  the SRQL service applies it to text and attribute values it returns, so
  the UI, the JSON API and MCP are covered by one setting. It is off by
  default.
- The web UI's existing display-time redaction is not touched by this
  change.
- `ServiceRadar.Logging.SecretRedaction` stays for ServiceRadar's own
  console and crash logs. That is unrelated to ingestion.
- Three neighbours are not changed. Notification payloads keep their own
  redaction (`add-notification-platform`). Credential material that
  ServiceRadar itself brokered is still rejected or redacted from plugin
  results by core's owner (`add-external-secret-provider-broker`). The
  `redacted_cmdline` field of flow attribution is produced at the edge.
- `Logs` is the only processor that redacts today, so this is one deletion.

What the owner accepts with this: a secret that a device or application
logs is stored as sent, in the warehouse, in object storage and in backups,
and is visible to anything that reads the store without going through
SRQL. An operator who must not store such values filters them before they
are stored, with a collector rule; that already works and costs only those
who use it.

The pending `accelerate-log-ingestion` delta names redaction as something
the binary path preserves. This change amends that wording (task 0.4).

### D11: Replica set, settings, identity, footprint

- **Deployment.** A plain Kubernetes Deployment. Replicas are
  interchangeable; there is no coordinator, no leader and no setting that
  must equal the replica count. Adding a replica adds throughput on
  unordered streams at once and on ordered streams when leases rebalance.
- **Stop.** On SIGTERM a replica stops pulling, flushes its coalescers,
  acknowledges what committed, releases its block leases as planned
  handoffs, and returns every message it still holds with an immediate
  negative acknowledgement. Nothing waits out `ack_wait`.
- **Crash.** Messages held by a dead replica are redelivered after the short
  `ack_wait` of D4. Block leases expire and move.
- **Scaling.** Optional autoscaling on consumer lag. A disruption budget and
  topology spread come with the chart.
- **Readiness.** Ready means: bound to the durables its enabled datasets
  need, snapshots valid, store reachable. A durable that is not expected in
  the active configuration (the exposure durables without StarRocks) is not
  waited for. A replica that is not ready pulls nothing.
- **Settings.** `TelemetryWriterSettings` in CNPG with code defaults: flush
  rows, bytes and age per dataset, load concurrency bounds, in-flight
  budget, bucket counts. Core publishes them; the writer applies a change
  without a restart. Helm carries only what Kubernetes needs: replicas,
  resources, endpoints, secret references.
- **Identity.** SPIFFE and mTLS like every other internal service. A NATS
  identity that may consume its durables, acknowledge, publish candidates,
  state inputs, dead letters, notifications and its own metrics, and read
  the snapshot buckets. StarRocks and CNPG credentials are internal service
  credentials, so they are Kubernetes secrets; no device or integration
  credential is involved.
- **Footprint.** At idle a replica holds long-poll pulls and nothing else. A
  gate bounds idle memory and CPU for the single-replica install (D15).
- **Health.** Each replica publishes its health and metrics through
  JetStream. Cluster health lists every writer replica, and reports the
  writer unhealthy when none is ready.
- **Everywhere core is deployed.** Helm, Docker Compose and the control
  plane's rendered installs all gain the service in the same release.

### D12: Edge records

Edge records carry everything agents send. Today each record is handled
alone: checks, then a CNPG transaction for the delivery slot and the ledger,
then the contract's projector. The bulk contracts' projectors only republish
the payload to a dataset subject, where a second processor decodes it again.

The split:

- **Envelope checks move to the writer**: publication identity and
  provenance headers, slot scope against the record, agent match, the
  core-signed late-admission grant and interval revocation. Grants and
  revocations come from a snapshot (D8). A record that fails a check is
  refused exactly as today.
- **Bulk contracts** (`streams.md`) are decoded and stored by the writer in
  the same pass. Their republish and second decode disappear.
- **The ledger stays in core.** For every record the writer publishes a
  ledger state input (scope, agent, spool, sequence, event id, digest,
  contract). For a state-bearing contract the input also carries the decoded
  record, and core commits slot, ledger and projection in one transaction,
  as it does now.
- **Batching.** Core's edge owner commits many ledger inputs in one
  transaction. Today that transaction is per record.
- **Never terminated.** An edge record is never ended with a terminal
  acknowledgement. A record that cannot be processed is copied to the
  edge-record dead-letter stream with its original bytes and headers, and
  the source is acknowledged only after that copy has a PubAck. Whoever
  decides the refusal holds the bytes: the writer for envelope and decode
  failures, core's owner for ledger and projection failures.
- **Recovery control** stays in core, as a state input, with its receipt
  rule unchanged.

Open point, for task 0.6 and the owner: a revocation takes effect when the
writer loads the snapshot that carries it. The proposal is a bound of a few
seconds plus an immediate push on revoke. If revocation must be effective
before the next record is accepted, the envelope check for grants stays in
core's owner and the writer stores bulk payloads only after the owner's
verdict.

### D13: Failures

| Failure | What the writer does |
|---|---|
| Store unreachable, restarting or overloaded; CNPG unavailable | keeps the body, retries with a capped, growing pause, sends in-progress acknowledgements, lowers load concurrency. No delivery limit applies. The source stream holds the backlog |
| A publish of a candidate, state input or dead letter is refused | retries in place, in order for its key. Never a negative acknowledgement for a publish failure |
| The store rejects a load for its data, or filters rows out of it | splits the body by source message until the failing messages are isolated, loads the rest, and dead-letters the failing ones |
| A message cannot be decoded, or fails validation | dead-letters it |
| A dead letter | copied to `TELEMETRY_DLQ_V1` (or the edge-record dead-letter stream) with its bytes, headers and reason; the source is ended only after the copy has a PubAck |
| Some units of a message's work succeed and others fail transiently (exposure buckets, per-table loads) | what succeeded is not redone; only the failed unit is retried. Expected contention between replicas is not logged as a warning |
| A snapshot update is invalid | keeps the last good version and reports it |

Durables the writer consumes have an unlimited delivery count with a
back-off list, carrying the fix #7833 landed in the Elixir EventWriter for
#7823 so that no transient store failure ends a delivery on any stream. What
remained after #7833 is that a message given up after repeated failures is
ended with only a log line and no copy kept; the writer's dead-letter stream
closes that gap (delivering the dead-letter copy of
`scale-alert-evaluation-pipeline` task 6.5).

### D14: One switch, proven first

**Parity oracle.** Invented fixtures for every stream, and the rows,
candidates, state inputs and publishes they must produce, are committed as
files. Two tests read them:

- an Elixir test runs the fixtures through today's processors and fails when
  their output differs from the files;
- a Rust test runs them through the writer's transforms and fails when its
  output differs, field for field, ids included.

A deliberate difference (no redaction, no republish hop, stateful alerts
through candidates) is listed in the oracle with its reason. Because both sides are
held to the same files, a change to an Elixir processor before the switch
must update the files, and the Rust side then fails until it follows. A fix
to transform behavior cannot be left behind.

**Carried fixes.** The oracle does not see runtime behavior: pulls, retries,
acknowledgement, logging. `carried-fixes.md` lists every such fix made to the
Elixir EventWriter since the baseline commit, with the design decision that
carries it and the gate case that proves it. #7812, #7825, #7831 and #7833
are the first entries. Task 9.2 reconciles that list against the commit
history of the EventWriter paths before the switch.

**The switch.** One release:

1. Core ships without Broadway EventWriter, with its state owners, and with
   the alert block owners of `scale-alert-evaluation-pipeline`.
2. The writer Deployment is added.
3. Durable names, filters and cursors are unchanged wherever the stream
   layout is unchanged, so the writer resumes where EventWriter stopped.
4. Streams that feed no alert rule and need no order (flows, OpenTelemetry
   traces and metrics, RUM, MTR, availability) are shared at once: while old
   core replicas still run, they and the writer pull from the same durables.
   Each message is handled by one of them, and both write the same rows
   under the same ids, so nothing is lost or doubled.
5. Alert-feeding streams (logs, events, metrics) and ordered streams are
   different: two routers must never handle one key. The writer does not
   consume them until the cutover marker of
   `scale-alert-evaluation-pipeline` exists, which that change writes only
   when no pre-cutover replica runs. From the moment the last old replica
   stops until the marker exists, those streams lag and lose nothing; the
   writer then drains them. That window is measured in the rehearsal.

There is no runtime compatibility layer and no way back to the Elixir
EventWriter after the marker. A fault after the switch is fixed forward. The
rehearsal that makes this acceptable is D15 gate W6, run before every
release cut until the switch has shipped.

### D15: Gates that can fail

| Gate | Where | Fails when |
|---|---|---|
| W1 transform floor | per PR, RBE, Criterion | records per core-second for any dataset drops below its floor. Budgets to confirm: 5 us per log record without rules, 1 us per metric point, 2 us per flow record |
| W2 parity | per PR, RBE | any transform differs from the oracle outside the listed deliberate changes |
| W3 faults | per PR, RBE, with a NATS server and a fake store | a store outage longer than any back-off list, overload responses, a poison message in a batch, a replica killed mid-flush, a refused publish: any loss, any duplicate row, any terminal acknowledgement for a transient failure, a poison message that is not in the dead-letter stream |
| W4 replica set | in-cluster, disposable namespace | scaling 1 to N to 1 and a rolling restart under load lose or duplicate a record, break per-key order on an ordered stream, or leave a message undelivered longer than the bound |
| W5 footprint | per PR | the single-replica install's idle memory or CPU exceeds its bound |
| W6 fleet scale | in-cluster, before every release cut | 1,000,000 and then 2,000,000 records/s for one hour: any loss or duplicate counted by synthetic ids, lag that does not return to zero, or p99 time-to-queryable over its bound |

W6 uses the synthetic fleet generator of `scale-alert-evaluation-pipeline`
task 1.2 and extends its gate G4. Two mixes are run: that change's capacity
mix scaled to 2,000,000 records/s (about 250,000 logs, 17,000 direct and
promoted events, 1,240,000 metric points and 500,000 flows per second, about
430 MB/s on the wire), and a log-heavy mix of 1,000,000 logs/s, because logs
cost the most per record.

The reference topology is part of the gate: writer replicas and cores, NATS
servers and disks, StarRocks compute nodes, bucket counts. The gate writes
the measured figures into the capacity page, replacing every budget above.

## Capacity outside the writer

A target the writer meets alone means nothing, so the dependencies are
stated:

- **JetStream.** About 430 MB/s of ingress at the reference mix, and with R3
  every server writes every replica. One stream has one write leader, so each signal
  needs several streams (`scale-alert-evaluation-pipeline` 6.1 and 6.2,
  `partition-log-ingestion`) on NVMe.
- **StarRocks.** Compute nodes sized by the gate, and bucket counts per D9.
  At the default one-year retention the reference mix is about 1.2 to 2.5 PB
  of object storage, scaled from the 0.5 to 1 PB that
  `scale-alert-evaluation-pipeline` derives for about 807,000 records/s.
- **Collectors.** Batching and pipelined publishes, and cheaper rule
  evaluation (D7): at 1,000,000 logs/s the bundled rules alone would cost
  tens of cores if every rule ran on every record.
- **The lab.** Two of the lab hypervisors are joined at 1 Gb/s, which
  carries about a quarter of the reference mix. W6 at full rate runs with
  generator, NATS, writer and StarRocks on one side of that link, or after
  the planned 10 Gb/s upgrade.

## Risks / Trade-offs

- **A big-bang switch.** Every stream changes implementation in one release.
  Mitigation: the oracle, the fault gate and the scale rehearsal run on every
  PR and before every cut; shared durables make the unordered streams safe
  during a rolling deploy; alert-feeding and ordered streams wait for the
  marker and lag meanwhile, which delays logs, events and metrics for the
  length of the cutover.
- **Coupling to `scale-alert-evaluation-pipeline`.** The two changes now
  switch together, which makes both later than either alone. The alternative
  is a throwaway Elixir router.
- **Parity of thousands of lines of row building.** A field mapped
  differently is silent. Mitigation: the oracle compares every stored field,
  and fixtures are generated to cover every branch a processor has.
- **Four intricate owner protocols** (edge records, exposure delivery,
  analytics lifecycle, Trivy promotion). They dominate the schedule and the risk. Task 0.6
  gates their code on a written, reviewed protocol.
- **Secrets at rest** (D10). Accepted by the owner; the read-time policy and
  collector rules are the controls.
- **Snapshot staleness for grants** (D12). Open point.
- **Size.** About 36,000 lines of Elixir ingestion code are replaced:
  roughly half is ported to Rust, the rest is reshaped into core owners. A
  rough guess is 40 to 60 gated pull requests over three to five months.

## Migration Plan

1. Land the fixes of tasks section 1 in the Elixir EventWriter now. They
   are correctness fixes or deletions, not rework.
2. Capture the parity oracle and build the gates (tasks section 2).
3. Build the shared crates and the service, dark (sections 3 to 5).
4. Build core's state owners behind the same oracle (section 6).
5. Rehearse the switch on a disposable namespace from a populated backlog,
   including `scale-alert-evaluation-pipeline`'s cutover (section 9).
6. Ship the switch release. Delete the Elixir EventWriter in it.
7. Archive `scale-event-writer-across-core-replicas` before this change is
   archived, because this change removes the requirements it adds.

Rollback: before the switch release, nothing is live. After the cutover
marker, forward only.

## Open Questions

1. Grant revocation: is a bound of a few seconds acceptable, or must a
   revocation hold before the next record (D12)?
2. If the gate shows the primary-key index limits logs or flows, may those
   tables become duplicate-key tables with label idempotency (D9)?
3. Where does W6 run at full rate before the lab has 10 Gb/s links?
4. Should the web UI's display-time redaction also follow the optional
   policy, so one setting governs every reader (D10)?
5. Is the read "all datasets" right for the state-bearing families as D2
   draws it (the writer consumes and decodes, core applies), or should any
   of that state move to Rust as well?

### Direct Kubernetes collector transport

The node list and public endpoint list are full replacements. Use versioned
protobuf snapshots so a malformed delivery cannot masquerade as an empty list.
The endpoint payload uses the existing public endpoint protobuf. Direct
publishers leave agent identity empty. Agent spooling and its grant-bound
projector keep their separate local interface. The Rust writer validates the
wire data, partitions on cluster ID and passes the original binary to Core.
Core decodes once for the inventory projection.

Report resources have dynamic nested fields. The sidecar encodes those as an
OTLP KeyValueList before publish and reuses the bytes for retries. The writer
projects log attributes for storage, and hands the field list to the state owner.
Promotion and readiness still happen in Core. Coordinate the change on the three
subjects with a drain of pending deliveries before switching formats. There is
no JSON fallback.
