---
title: Durable Edge Records
---

# Durable Edge Records

Every piece of durable data an agent collects reaches the platform as an
**edge record**: a signed, typed record that the agent writes to an on-disk
spool and delivers to `agent-gateway`. The agent lets go of a record only once
the gateway has stored it in NATS JetStream or the agent has handled a
[permanent rejection](#permanent-rejections). EventWriter then projects
each record from the primary stream into storage exactly once; an audit-stream
record gets only its ledger row, and a security-quarantine record is held in
JetStream without being written anywhere. This is the only path for agent data. It has no on/off switch in
Helm, in the environment or in CNPG, and it runs the same way on Helm, Docker
Compose and hosted installs and on package-installed agents.

This page explains the guarantee, how a record moves through the system, what
grants a producer needs, how failures are handled, and how to operate and
troubleshoot the pipeline. Per-family routing details (which subjects a record
is republished to, which ingestor stores it) are in
[Data Pipeline](./data-pipeline.md).

## What the pipeline guarantees

- **Nothing is reclaimed before it is resolved.** A record stays in the agent
  spool until the gateway has published it to a replicated JetStream stream and
  received the PubAck, or has rejected it permanently. Only then does the
  gateway acknowledge it. The agent needs durable local acknowledgements
  for the entire segment before it can reclaim the space.
- **Each record is stored once.** For a primary-stream record, EventWriter
  claims the delivery slot and the event ledger row in the same database
  transaction as the projector's writes; an audit-stream record claims only
  the slot and ledger row, and a security-quarantine record writes nothing. A redelivered or replayed record that the ledger already
  holds writes nothing.
- **Restarts do not lose data.** The agent spool is on disk, the edge-record
  streams are file-backed and replicated, and every hand-off of an accepted
  record between them is acknowledged only after the next stage holds it.
  After an agent, gateway, NATS or core restart, unacknowledged records are
  redelivered. The primary stream keeps a record until EventWriter acknowledges
  it. When its backlog fills, new records wait in the agent spool.
- **Loss is counted, never silent.** Where data cannot be carried (a producer
  queue overflowing while it waits for a grant, a record the gateway rejects
  permanently, a projection that keeps failing) it is counted, quarantined or
  dead-lettered, and it shows up in metrics, alerts or the readiness report.
  The one deliberate exception is flow attribution without StarRocks: core
  acknowledges those records and discards them (see
  [EventWriter projects the record](#4-eventwriter-projects-the-record)).

The guarantee starts when a producer's record is admitted to the spool.
Before that, a producer applies the hold rules in
[Without a grant](#without-a-grant).

The retired status path worked differently. Agents sent metrics, results and
inventory inside `StreamStatus`/`PushStatus` messages, drained from memory
before the send succeeded, and the gateway published several of them without
waiting for a PubAck or kept them in a bounded in-memory buffer. A restart or a
slow consumer at the wrong moment lost data without a trace. The status RPCs now
carry only latest-wins summaries (see [What stays on the status
RPCs](#what-stays-on-the-status-rpcs)).

## How a record travels

```mermaid
flowchart LR
  subgraph Agent["serviceradar-agent"]
    P["Producers\n(sysmon, SNMP, sweeps,\nplugins, discovery, ...)"]
    S[("Bounded lane generations\n(on disk)")]
    TX["Lane senders"]
    P -->|"append under grant"| S --> TX
  end

  subgraph GW["agent-gateway"]
    AU["Verify signature, grant,\nidentity, scope, epoch"]
  end

  subgraph JS["NATS JetStream"]
    PRI["TELEMETRY_EDGE_RECORD_V1_BULK"]
    AUD["..._AUDIT_V1_BULK"]
    QUA["..._SECURITY_QUARANTINE_V1_BULK"]
    DLQ["TELEMETRY_EDGE_RECORD_DLQ_V1_BULK"]
    REC["TELEMETRY_EDGE_RECORD_RECOVERY_V1"]
  end

  subgraph Core["core (EventWriter)"]
    EW["EDGE_RECORD consumer\n+ per-contract projector\n+ event ledger"]
  end

  Store[("CNPG or StarRocks")]

  TX -->|"EdgeRecordIngestService.Stream (mTLS)"| AU
  AU -->|"authorized: publish, wait for PubAck"| PRI
  AU -->|"or, audit delivery"| AUD
  AU -->|"or, compromise-revoked key"| QUA
  AU -.->|"resolved watermark"| TX
  AU -->|"authoritative recovery control"| REC
  REC --> EW
  PRI --> EW --> Store
  AUD --> EW
  EW -->|"projection keeps failing"| DLQ
  DLQ -.->|"replay to its source stream"| PRI
  DLQ -.->|"or, if it came from audit"| AUD
```

### 1. Producers append to the spool

Each producer builds and validates a typed record for its output contract before
admission. Its exact bytes stay fixed across retries. Records enter bounded
generations in independent data and recovery lanes, sharing one disk budget.
The spool lives in
`/var/lib/serviceradar/agent/edge-records` on Linux and macOS and in
`C:\ProgramData\ServiceRadar\data\agent\edge-records` on Windows, unless the
agent config sets `edge_record_sender.spool_dir`.

- **Budget.** The spool's byte budget is 1 GiB unless core sends another in the
  agent config (`edge_spool_max_bytes`, from the
  [edge pipeline settings](#settings)). A budget below current usage only
  refuses new appends until the spool drains under it; nothing already spooled
  is dropped. A configured budget below the required recovery reserve is refused;
  producer admission stays paused until a valid budget arrives. Delivery and
  recovery continue against the retained accounting, and the agent logs the
  refused value.
  One active recovery reserves 47 MiB within the shared budget, plus a 1 MiB
  physical free-space floor. These bytes cover bounded copies, both journals,
  control attempts and retained evidence. Mandatory rejection archives remain
  charged after recovery; when they exhaust the budget, admission stays paused.
- **Admission marks.** Producer admission pauses once the spool's ordinary
  bytes reach 80% of the budget's ordinary ceiling and resumes only once
  reclaim brings them down to 50%. The room above the high-water mark is kept
  for records already in flight. A refused append is retryable backpressure:
  the producer keeps the record and tries again.
- **Reclaim.** Resolved bytes still count against the budget until the agent
  durably checkpoints and cleans up the drained segment. If another recovery
  occupies the slot, only a segment with every record accepted can use ordinary
  space for the checkpoint and filesystem metadata. The free-space floor still
  applies. Any permanent rejection, including a relocation to late admission,
  requires a free recovery slot. The sender retries deferred cleanup on idle
  polls for both ordinary and late records, even after restart. No new traffic
  is needed.
- **Fairness.** Between the two marks, the remaining room is shared byte-fairly
  between producer flows. A flow is admitted while it has taken less than a
  fixed quantum more than the least-served flow, so one busy producer cannot
  starve the others.

Records are sized to their contract's bounds (512 KiB for metric records).
Metric batches and unleased sweep results too large for one record are split
into several. Input that no single record can hold is not split: a metric
point or an OTLP relay record that large is dropped and counted (the relay
record is still acked to the add-on), and an endpoint-inventory scan that
cannot form a record is dropped once and its upload marked failed.

### 2. The sender delivers to the gateway

The sender opens `EdgeRecordIngestService.Stream` to `agent-gateway` over mTLS.
Each configured lane has one worker, with one bounded generation session at a
time; a stalled data session cannot prevent recovery delivery. Each session
sends unresolved records in sequence order within its immutable generation.
It requests 8 MiB of byte credits and 256 frame credits. By default, the
gateway grants up to 64 frame credits per session so reconnecting agents
share the lane publisher queues fairly.

Each worker polls every 30 seconds by default. A plugin event such as a camera
alarm can request a drain before the next poll. After a requested drain ends,
the worker waits one second before handling another request.

During a drain, the worker immediately starts another session if the gateway
resolved at least the first record sent in the previous session, even if that
session used only part of its credits. The drain stops when the lane is empty,
a session fails, or the gateway makes no such progress.

Signature and contract validation runs locally at the gateway. It checks the
exact record digest, the record's structure, the signed
production grant (and any source authorization or delivery grant), that the
record's origin is the authenticated agent, the network scope, route and
traffic class, the validity window, and the registry epoch the record names.
It then admits the record against the exact contract entry of that signed
epoch.

Publication also requires a current recovery-coverage lookup from core and CNPG
for the signed scope, authenticated agent, source generation and lane. This
applies to every signed delivery session, including generations with no recovery.
The first frame obtains the lookup; the session may reuse it for at most five
seconds from the request's start. The same deadline follows queued records to
the publisher. An unavailable or expired lookup withholds publication and closes
the session retryably; the agent retains its records. A generation fence or
consumer-applied coverage beyond the session's watermark also closes that source
session, so the agent must obtain signed recovery completion before proceeding.

The gateway selects an authoritative, audit or security-quarantine publication.
Authoritative recovery controls use the dedicated recovery stream; other
authoritative records use the primary stream. Late-fenced deliveries and late-admission records core decided AUDIT use audit,
and records signed by a compromise-revoked key use security quarantine. The
gateway waits for the PubAck before reporting the sequence as resolved. Acks carry a
contiguous **resolved watermark**: the first sequence a session cannot resolve
(withheld, paused or retryable) caps the lane, and the agent's next session
replays from it. A [permanent rejection](#permanent-rejections) resolves
the sequence as rejected.

### 3. JetStream holds the record

| Stream | Subject | What it holds | Read by |
| --- | --- | --- | --- |
| `TELEMETRY_EDGE_RECORD_V1_BULK` | `telemetry.edge-record.v1.bulk.pNN` | authoritative records | EventWriter `EDGE_RECORD`: ledger and domain rows |
| `TELEMETRY_EDGE_RECORD_AUDIT_V1_BULK` | `telemetry.edge-record-audit.v1.bulk.pNN` | valid records delivered after their producer's fence moved (`LATE_FENCED_DELIVERY`), and late records core's late-admission grant decided AUDIT (`LATE_ADMISSION`) | EventWriter `EDGE_RECORD_AUDIT`: ledger row only |
| `TELEMETRY_EDGE_RECORD_SECURITY_QUARANTINE_V1_BULK` | `telemetry.edge-record-security-quarantine.v1.bulk.pNN` | records signed by a compromise-revoked key | logged and counted, nothing written |
| `TELEMETRY_EDGE_RECORD_DLQ_V1_BULK` | `telemetry.edge-record-dlq.v1.bulk.pNN.<contract>.v<version>` | records whose projection kept failing | replay only |
| `TELEMETRY_EDGE_RECORD_RECOVERY_V1` | `telemetry.edge-record-recovery.v1` | frozen recovery pages and tombstones | EventWriter recovery consumer: durable receipt and repair effects |

Recovery uses a work queue with a fixed byte limit, no age expiry and `DiscardNew`. A full
queue refuses publication, leaving the agent responsible for the record.
Incomplete manifests may acknowledge durable individual receipts; unresolved
mapping work is deferred until the consumer can commit its effects. Recovery
controls do not fall into the ordinary projection dead-letter path.

`pNN` is the partition derived from the record's network scope. In the
dead-letter subject, `<contract>` is the contract id lowercased with every
character outside `[a-z0-9_-]` replaced by `_`, so `serviceradar.metrics.batch`
version 1 dead-letters under
`telemetry.edge-record-dlq.v1.bulk.pNN.serviceradar_metrics_batch.v1`.

All five streams are file-backed and use three replicas (capped to
`nats.replicas`). The primary and audit streams use `WorkQueue` retention
with one owning EventWriter durable each, so a record leaves the stream once
EventWriter acknowledges it and the stream holds only the unwritten backlog.
They have no `MaxAge` (`0`) and refuse new messages when the backlog reaches
their byte limit (`DiscardNew`); the gateway then withholds the delivery
acknowledgement and the agent spool keeps the bytes and retries. A record that
is never acknowledged does not expire: it raises
`ServiceRadarEdgeRecordBacklogPressure` once the stream passes 80% of its byte
limit. The security-quarantine, dead-letter and recovery streams also have no
`MaxAge` and refuse new messages when full (`DiscardNew`), so nothing ages out
of them; a refused quarantine or recovery publish leaves the sequence
unresolved and the agent keeps the bytes.

An install created with the earlier `Limits` primary or audit stream is
converted on upgrade: NATS cannot change a stream's retention in place, so
EventWriter's periodic edge-retention check seals the stream (publishes are
refused and stay in the agent spool), waits for its durable to drain it,
deletes it and recreates it as `WorkQueue` under the same name. If the drain
does not finish in time the stream is unsealed and the cutover retries on a
later check.

EventWriter's compiled defaults are 1 GiB for the primary stream and 64 MiB
for each of the other three ordinary streams and the recovery stream. On a Helm
install the chart's JetStream profile (`nats.jetstream.profile`) sets the
sizes. The chart data in
`helm/serviceradar/files/jetstream-profiles.yaml` is authoritative for current
per-profile caps. `core.eventWriter.streams.<stream>.maxBytes` overrides any one
of them (see [Helm Configuration](./helm-configuration.md)).

### 4. EventWriter projects the record

EventWriter's `EDGE_RECORD` consumer reads the primary stream one record at a
time. The record's output contract selects its projector from
`ServiceRadar.Edge.ContractCatalog`; a contract that is not in the catalog is
refused. For each record, EventWriter claims the delivery slot and the event
ledger row in one transaction, and the projector's database writes run inside
that transaction.

A projector whose destination is a JetStream subject (metrics, OTel, logs, flow
attribution) republishes the record's payload there before the transaction,
only for a fresh primary delivery, so existing consumers on those subjects
(storage, alerting, anomaly detection) keep receiving it. For metrics, telemetry
batch publications, enabled flow attribution and OTLP relay chunks, the
projector waits for a JetStream PubAck. Redelivery reproduces the same
`Nats-Msg-Id`, so JetStream drops repeats within its duplicate window.
Use the projector's message id when investigating duplicates.

- Standalone metrics use the edge record's event id.
- Telemetry batch metrics, external topology, OCSF events (including edge
  anomaly verdicts) and single OTel logs use a UUID hashed from the edge
  event id and the record's original zero-based index in the batch.
- Flow attribution uses `<event uuid>:<split index>`.
- OTLP relay uses each inner `TelemetryRecord`'s `event_id`, falling back to
  `<edge event uuid>:<index>` when empty.

Telemetry storage follows the platform rule: StarRocks when it is enabled,
CNPG otherwise; flows and flow attribution are stored only in StarRocks.
Without StarRocks, flow attribution is disabled: a flow-attribution record
commits its ledger row and publishes nothing, with no drop counter, quarantine
or dead letter, and enabling StarRocks later does not republish it. Inventory and discovery
records are handed to the existing ingestors (sync, mapper, workload identity,
endpoint inventory, bumblebee and so on).

## Grants and the contract registry

### The contract registry

Each kind of edge record has an output contract, identified by a contract id
and version (for example `serviceradar.metrics.batch` version 1). The release's
`ServiceRadar.Edge.ContractCatalog` lists every contract with its authority
model, bounds, payload message and projector.

Core derives the contract registry from that catalog. Each contract's bundle
digest and the registry snapshot digest are computed from the catalog alone, so
the registry is a reproducible function of the release. Core records it in CNPG
(`platform.edge_contract_registry_epochs`) as a **registry epoch**, signed with
its issuer key. Derived epochs are numbered from 1,000,000, above every
hand-written registry label of earlier releases. On a fresh install, and on the
upgrade from the static registry, the first derived epoch activates at once. A
later release whose catalog differs is recorded as a candidate epoch; nodes keep
signing under the active epoch until the candidate activates.

Every 30 seconds the cluster coordinator checks whether the candidate can
activate. It activates the candidate only when every connected core node runs
the candidate's catalog, every live gateway has reported within the last two
minutes that it installed the candidate, and every connected node answered.
Contracts added in the new release get standing grants from that point, on each
agent's next config poll.
The previous epoch then drains, and stays in the trust snapshot, until no
standing grant signed under it and no sweep slot leased under it can still be
valid. After that it is retired. A candidate that no live core node has run for
a full standing-grant window, for example after a rollback, is retired without
activating. The [cluster status panel](#cluster-status-panel) names whatever
keeps a candidate waiting.

Core and EventWriter verify each epoch row's signature every time they load it.
A row that fails verification is left out and reported as
`registry_epoch_signature_invalid`; if the active epoch fails, core issues no new
grants. Gateways fetch core's trust snapshot over ERTS every five seconds. It
carries every non-retired epoch, and the gateway verifies each epoch's
signature before installing the registry; one epoch that fails refuses the
whole registry member, and the gateway reports the refusal to core on its next
refresh. A snapshot expires 30 seconds after the request that fetched it, so a
gateway that cannot reach core stops authorizing on stale trust. Delivery can
pause sooner: the independent recovery-coverage lookup above expires after five
seconds and requires both core and CNPG. Retained agent records retry when that
lookup becomes available. Agents never see the registry itself, only the
contract references inside their signed grants.

### The issuer key

The edge issuer key is the Ed25519 key that signs registry epochs, standing
grants, sweep leases and delivery grants. Its 32-byte seed is stored in CNPG
(`platform.edge_issuer_key`), encrypted at rest. The first boot that finds no
stored key imports the seed from the chart-generated `edge-issuer-seed` Secret if
one is mounted (`SERVICERADAR_EDGE_ISSUER_KEY_FILE`), so grants and epochs signed
before the upgrade keep verifying; otherwise it generates a new seed. Once a key
is stored, the file is never read again. Gateways receive only the public key.

### Standing grants and sweep leases

A producer may emit records for a contract only while it holds a signed
production capability for it. There are two kinds:

- **Standing grants**, for everything the agent runs on its own schedule from
  the config core delivered. Core issues one grant per agent and contract for
  every standing-grant contract in the active epoch, as long as the agent's
  partition has a row. Grants travel in the agent config
  (`AgentConfigResponse.edge_output_grants`). Each is valid from five minutes
  before the UTC day it was issued in until eight days after that day starts,
  so records spooled during an outage of about a week remain deliverable.
  Core revokes an agent's grants when its identity is superseded or its
  certificate is revoked.
- **Sweep leases**, for sweeps core schedules. A leased sweep slot carries a
  signed plan, and its results (`serviceradar.sweep.observation`) are
  authorized by the lease. Leasing also requires the agent to report the
  `sweep_lease_plan_checks:v1` capability.

A leased sweep's host results become durable only when they are spooled. The
agent holds a completed host (one with every check in the plan) in memory
until its batch fills or the scan ends, and spools it no later than the slot's
collection window close: a scan still running near the window close stops a
few seconds early, spools every host it completed, and reports the slot
incomplete. A host missing a check is never published. A crash or restart in
the middle of a scan loses that slot's unspooled hosts by design. Sweep
results are periodic samples, and the next slot replaces them. A slot that had
spooled nothing is run again from the start if its window is still open after
the restart.

When an agent has been offline past its grants' window, the sender asks the
gateway for **delivery grants** (`RenewEdgeDeliveryGrants`) for the spooled
records whose production grant lapsed. Core issues one for each record whose
producer assignment still belongs to the agent and is active, and the backlog
drains under it. A revoked assignment gets no delivery grant, and the gateway
then refuses its records as a stale fence. When the sender cannot obtain
delivery grants it logs `Edge record sender could not obtain delivery grants`.

### Without a grant

A producer that holds no grant for its contract (before the first config, after
a revocation, or in a partition with no row) or that has no open spool treats it
exactly like a spool refusal. It never sends that data on the status path:

- Sysmon, SNMP, ICMP, netperf and periodic sweep summary samples wait in the producer's bounded queue. When the queue
  overflows, the oldest entries are dropped and counted as
  `agent_edge_record_dropped_samples_total{reason="awaiting_grant"}`.
- Plugin telemetry returns an error to the guest when the spool cannot accept
  its batch. A checkpointed plugin can retry with the original event IDs before
  advancing its cursor.
- Flow attribution stops draining the netprobe sidecar. The sidecar keeps the
  events that still fit and counts what its channel drops; the next batch
  reports that count, and the dropped events are not kept.
- Every other producer stops reading its source, which keeps the data: plugin
  results, mapper and netprobe discovery, workload identity,
  Kubernetes public endpoint, endpoint inventory and bumblebee snapshots,
  unleased sweep results, and OTLP relay frames (which stay unacked in
  the add-on's own spool). MTR checks do not run without both their grants, and
  a sync run does not start without its grant.
- Each push cycle a producer spends holding for a grant is counted as
  `agent_edge_record_grant_holds_total{producer}`.

Records already built under an earlier grant are appended before anything new
is read.

## Supported data families

Core issues standing grants for these contracts (all version 1):

| Contract | Data |
| --- | --- |
| `serviceradar.metrics.batch` | sysmon, SNMP, ICMP, netperf and MTR metrics, the periodic sweep summary, and the metrics of unleased sweep results |
| `serviceradar.sweep.unleased_results` | results of sweep groups the agent runs from its own config |
| `serviceradar.telemetry.batch` | Wasm plugin and native add-on telemetry (metrics, OCSF events, OTel logs, add-on discovery) |
| `serviceradar.mtr.scheduled_trace` | full MTR traces, from agent-scheduled checks and sweep groups with `mtr` mode |
| `serviceradar.netprobe.flow_attribution` | netprobe flow-attribution windows |
| `serviceradar.otlp.relay` | OTLP traces, logs and metrics relayed by add-ons |
| `serviceradar.addon.record` | opaque records relayed by add-ons through `record-relay:v1` |
| `serviceradar.plugin_results.batch` | Wasm plugin results |
| `serviceradar.mapper.devices.batch` | mapper device discovery |
| `serviceradar.mapper.interfaces.batch` | mapper interface discovery |
| `serviceradar.mapper.topology.batch` | mapper topology links |
| `serviceradar.mapper.l2_inventory.snapshot` | mapper switching inventory |
| `serviceradar.mapper.routing.snapshot` | mapper routing state |
| `serviceradar.netprobe.discovery.batch` | netprobe discovery |
| `serviceradar.sync.page.batch` | integration sync pages |
| `serviceradar.workload_identity.snapshot` | workload identity snapshots |
| `serviceradar.k8s.public_endpoints.snapshot` | Kubernetes public endpoint snapshots |
| `serviceradar.endpoint_inventory.scan` | endpoint software inventory scans |
| `serviceradar.bumblebee.scan` | bumblebee exposure scans |

Leased sweep results use `serviceradar.sweep.observation` under their sweep
lease. Plugins and add-ons never get a contract of their own; they emit through
the telemetry and plugin-result contracts. How each family is projected is
described in [Data Pipeline](./data-pipeline.md).

### What stays on the status RPCs

`PushStatus` carries only ephemeral, latest-wins data:

- service status summaries (health heartbeats), including the agent
  capability status core reads add-on state from;
- mapper job run status summaries (`mapper_run_status`, latest-wins per job
  and trigger kind, acknowledged once `PushStatus` returns `received: true`);
- plugin-engine counters.

Control traffic (hello, config, the control stream, sweep lease delivery and
acks, certificates, credential grants, artifact transfer) uses its own RPCs.
RTSP and other live media are not records and are not on this pipeline.

The gateway refuses any durable data that still arrives on the status RPCs from
an agent built before this pipeline became the only path. It does not store,
forward or buffer it. It counts each refusal per agent and source family
(`serviceradar_agent_gateway_status_retired_source_refused_count{source}`, also
persisted as `agent_gateway_status_retired_source_refused_count` on
`metrics.agent_gateway`) and reports the agent as `agent_upgrade_pending`.

A status summary larger than its source limit is refused whole under the family
`oversized_summary`, never cut. The limit is 64 KiB for the agent capability
status (source `status`, service `agent`) and 4 KiB for every other summary. Any agent build can send one, so it is reported
as its own condition, `oversized_summary`, with the service that sent it and the
summary's size, not as an upgrade. Agent summaries carry counts rather than
per-target or per-group lists (the SNMP summary counts its targets, the sweep
summary counts its configured CIDRs and leased groups), so their size does not
grow with the agent's configuration; per-target data travels as edge records.
Each SNMP poll also emits a `snmp_target_available` metric point for its target,
1 or 0, and a failed poll's point carries the error whole in its `error`
metadata, so a target that returned no readings still reaches the platform.

A push that carried refused durable data is answered `received: false`, even
when its summaries were accepted and forwarded, so the older agent keeps that
data and retries it instead of discarding it as delivered. An oversized summary
alone does not withhold the acknowledgement.

## Failure handling

While the gateway is unreachable or enrollment is pending, the agent keeps
running configured checks on schedule. It reconnects and enrolls in the
background. Producers with valid grants can still append records to the local
spool within its admission limits. The agent waits for the gateway to accept
`Hello` on the current connection before sending `PushStatus`.

Standing grants live in memory. If the agent restarts offline, existing spool
records survive, but producers need fresh grants from the agent configuration
to append new records under those contracts. See [Without a grant](#without-a-grant).

### Restarts

- **Agent.** Each bounded generation keeps its own spool identity across restart.
  Unresolved records are sent again. An interrupted append can leave an allocated
  slot that never committed. The generation reports `spool_wedged` until recovery
  accounts for that slot; its sequence is never reused. Recovery freezes the
  source, journals its per-sequence evidence, copies committed records into a
  new generation and publishes bounded loss manifests on the recovery lane.
  A copy grant allows delivery before coverage is sealed. The agent cannot
  resolve or reclaim the copied records until coverage is sealed.
  Source deletion requires durable coverage and retained rejection evidence.
  Transient proof cleanup additionally requires signed consumer completion; a
  gateway PubAck alone cannot authorize it. Old flat storage is retained and
  reported as unsupported, with no migration or delivery path.
- **Gateway.** A record whose PubAck the agent never saw stays unresolved and is
  sent again. The JetStream message id is derived from the record's spool slot,
  and the EventWriter ledger treats a record it already holds as a replay.
- **NATS.** The gateway acknowledges only after a PubAck from a replicated,
  file-backed stream.
- **Core or EventWriter.** An unacknowledged message is redelivered. The
  projection and the ledger commit together, so a redelivery either projects a
  record that never committed or writes nothing.

### Permanent rejections

For `LATE_ADMISSION_REQUIRED`, the agent saves the original bytes in late
storage before recording the live rejection. The record awaits late delivery
instead of entering the local quarantine.

Any other record the gateway rejects permanently (for example one stamped with a
pre-derivation registry epoch, `static_registry_epoch`) is moved to the agent's
local spool quarantine before reclaim. The agent counts it and logs its rejection code once per
sender run. Delivery can advance while quarantine and reclaim wait for space.
See the `agent_edge_spool_quarantined_*`
and `agent_edge_spool_permanent_rejections_total` metrics below.

### Projection failures and the dead-letter stream

When a record's projection fails, EventWriter NAKs it with a backoff of 10, 20,
40 and then 80 seconds. When delivery 20 (about 25 minutes of retries) fails
too, EventWriter copies the record's original bytes and headers, plus
`Sr-Edge-Dlq-*` failure headers, to `TELEMETRY_EDGE_RECORD_DLQ_V1_BULK`, waits for
the PubAck and only then acknowledges the source. If the copy cannot be stored,
the source stays on the primary stream and keeps retrying. A republish the NATS
broker denies is dead-lettered on its first failed delivery, because retrying
cannot succeed until the permission changes. So is a record EventWriter refuses
(a failed check, a grant or assignment that is no longer current, a conflicting
delivery slot), because the same bytes are refused again on every delivery. A
decode that fails because a schema is not deployed yet or the decoder faulted
is not a refusal: it is retried like a failed write.

Fix the cause first (the `Sr-Edge-Dlq-Reason-Detail` header and the EventWriter
log name it), then list and replay from a core pod:

```bash
kubectl -n <namespace> exec deploy/serviceradar-core -- /app/bin/serviceradar_core_elx rpc \
  'IO.inspect(ServiceRadar.EventWriter.EdgeRecordDeadLetter.Replay.list(limit: 20), limit: :infinity)'

kubectl -n <namespace> exec deploy/serviceradar-core -- /app/bin/serviceradar_core_elx rpc \
  'IO.inspect(ServiceRadar.EventWriter.EdgeRecordDeadLetter.Replay.replay(limit: 20), limit: :infinity)'
```

Both can be scoped to one `Sr-Edge-Dlq-Reason` class or one contract, so a fixed
cause is replayed alone, and return a `next_sequence` for paging. Users with
`settings.edge.manage` can also inspect the held dead letters grouped by contract
and reason, and replay or purge a group, from the **Dead letters** section of
**Settings -> Cluster Status**. Replay republishes each record to its original
subject, restores its message id, and deletes the dead-letter copy only after
the PubAck. A record the ledger already holds writes nothing when it is
replayed, and a record that still fails is dead-lettered again. If the source
stream still holds a message with the restored id inside its duplicate window,
JetStream reports a duplicate, nothing is redriven, and the entry's result is
`{:error, :source_duplicate}`; the dead-letter copy is kept, so replay it
again once the window has passed. The full procedure, options, headers and result codes are in the
[dead-letter runbook](https://github.com/carverauto/serviceradar/blob/staging/docs/edge-record-dead-letter-runbook.md).

### Security quarantine

A record signed by a production or source key the trust snapshot marks
compromise-revoked goes to the security-quarantine stream. EventWriter logs
`Edge record held in security quarantine` with the stream sequence and writes
nothing. Delete a message only after investigating it. See the
[quarantine runbook](https://github.com/carverauto/serviceradar/blob/staging/docs/edge-record-quarantine-runbook.md).

### Messages expired before delivery

If the Rust telemetry writer has pending messages and its durable falls behind
the first sequence the stream retains, the stream has discarded messages the
writer never received. Core logs when this loss starts and stops and exposes
`serviceradar_event_writer_consumer_expired_before_delivery_value`.
The `ServiceRadarEventWriterMessagesExpiredBeforeDelivery` alert uses this
metric. The primary and
audit edge-record streams have no `MaxAge` and refuse new messages when full,
so this should not happen on them; if it does, a message was removed by hand
or the stream still uses the pre-upgrade `Limits` shape. Check the Rust
writer's delivery progress on the named durable and the stream configuration.

## Operating the pipeline

### Readiness report

The **Edge Pipeline Readiness** settings page (`/settings/agents/edge-pipeline`) lists
every agent that is off the pipeline, with the reason. The same report is
available as JSON from `GET /api/admin/agents/edge-pipeline-readiness`
(`{"ready": true|false, "data": [...]}`); both need the `settings.edge.manage`
permission. Each agent's conditions also appear on its detail page
(`/agents/:uid`) and in `GET /api/admin/agents`. A ready agent has no
condition.

| Condition | Meaning | What to do |
| --- | --- | --- |
| `partition_not_found` | The agent's partition has no row, so core issues it no grant and leases it no sweep. Detail: `partition`. | Create that partition. Core never creates one from an agent's claim. |
| `agent_disconnected` | No core node has seen the agent recently. | Check the agent and its connection to the gateway. |
| `agent_upgrade_blocked` | The release rollout cannot deliver a new agent build. Detail `cause`: `rollout_paused`, `no_published_release` or `no_release_artifact` (with `release` and `platform`). | Resume the rollout or publish a release with an artifact for the platform. |
| `spool_unavailable` | The agent reports a spool startup or recovery failure. Detail: `error`, plus retained health when available. | Inspect the reported failure and disk state. Preserve the spool and recovery files. |
| `no_live_gateway_on_active_epoch` | The agent's live gateway has not reported, within the last two minutes, that it installed the active registry epoch, so the agent's records cannot be admitted under it. Detail: `epoch` and `gateway_id`. | Check that gateway's trust refresh to core; it reports a refused registry on its next refresh. |
| `spool_wedged` | A generation contains unresolved coverage gaps. `gap_count` is the total; `generation_gaps` samples up to 32 generation/lane/sequence coordinates. The sample also carries unresolved count, age (or unknown), and bytes against budget. | Check recovery progress and its refusal reason. Preserve the spool files; deleting them loses records and recovery evidence. |
| `unsupported_legacy_storage` | `retained_legacy_bytes` reports storage from an agent before the lane format. Flat storage the old sender fully drained is removed at agent start and logged as `Retired drained legacy edge storage`. Committed records it still holds are handed off to late admission in order (`legacy_handoff_pending_records`, `legacy_handoff_reason` while that runs), and the flat storage is then retired and logged as `Handed off legacy edge storage to late admission and retired it`. Only entries no known layout accounts for stay retained. | A handoff pauses, copies nothing more and retries on its own while the agent has no trust snapshot, cannot look up a signing key, or has filled its rejection-evidence store. When `legacy_handoff_reason` is `insufficient_capacity`, the spool budget cannot yet hold a second copy of the pending tail; the agent logs `capacity_needed_bytes` and the handoff resumes on its own once `edge_spool_max_bytes` leaves that much free room. Entries no known layout accounts for are retained and never handed off. Never delete a flat tail that is pending handoff, and preserve any storage still reported as unsupported. |
| `late_pending_gateway_support` | `late_pending_records` counts records admitted late (handed-off tails and records a gateway resolved `LATE_ADMISSION_REQUIRED`) that wait for a gateway advertising late admission. | They stay on disk and charged to the shared budget until core and the gateway support late admission; nothing is dropped. |
| `spool_health_unavailable` | The spool opened but the agent could not read its health. Detail: `health_error` and the rest of the sample. | Check the agent log and the spool directory. |
| `spool_backpressure` | Producer admission is paused by the high-water mark or a refused runtime budget, or the spool reached its byte budget or holds more than 1 GiB of unresolved records. Detail: the spool sample. | See [The agent spool keeps growing](#the-agent-spool-keeps-growing). |
| `spool_stuck` | The spool holds unresolved records older than 15 minutes. Detail: the spool sample. | See [The agent spool keeps growing](#the-agent-spool-keeps-growing). |
| `agent_upgrade_pending` | The agent runs a build from before the edge-record cutover: its check-in carried no spool status, or the gateway refused durable data from it. Detail: `version`, and `refused_statuses` (count per retired source family) and `last_refused_at` when durable data was refused. | Upgrade the agent. Its refused data is not stored. |
| `oversized_summary` | The gateway refused status summaries from the agent over its source limit (64 KiB for the agent capability status, 4 KiB otherwise). The agent's edge records are not affected. Detail: `count`, `summaries` (each service's largest refused summary, with `bytes` and `limit`) and `last_refused_at`. | Report the service and size: a summary that large is an agent defect. Its summaries are not stored. |

The spool conditions, `no_live_gateway_on_active_epoch`, `agent_upgrade_pending` and `oversized_summary` come from
the agent's last check-in and its live tracker entry, so they are reported for connected agents only. The agent
samples spool health on every hello and control-stream heartbeat (about every 60
seconds), so these conditions do not depend on Prometheus scraping the agent. A
live sample takes precedence over the one persisted with the agent record, and the
next healthy sample clears the condition. Unsupported retained storage is
reported independently. An agent reports at most one active spool-health
condition, in the order `spool_wedged`, `spool_health_unavailable`,
`spool_backpressure`, `spool_stuck`. Agents that run from a
container image are upgraded with the image and are never reported as
`agent_upgrade_blocked`.

### Cluster status panel

**Settings -> Cluster Status** has an **Edge Pipeline** panel with one row per
output contract (sweep observations, metrics batches, plugin results, mapper,
sync pages, flow attribution and the rest of the supported families). For each
contract it shows, summed across every connected gateway and core node:

| Column | Meaning |
| --- | --- |
| Gateway admitted / refused / withheld | primary records JetStream stored as a new message (audit and security-quarantine deliveries are not counted), records rejected permanently, or records held back for the agent to send again |
| Dup / retry | publishes JetStream answered as a duplicate of a message it already stored (an agent replay), and publish attempts that did not store; neither moves Gateway admitted or Last admitted |
| Projected / Projector refused | first primary deliveries EventWriter committed (a replay or audit delivery is not counted), or records acknowledged without projecting |
| Failed attempts | projections that raised; JetStream redelivers each one |
| Dead-lettered | records stored on the dead-letter stream |
| Last admitted | how long ago JetStream last stored a new primary record of the contract; recent admissions with an old Last projected mean records are stuck between the gateway and EventWriter |
| Last projected | how long ago the contract last projected a record |

A record refused or withheld before its bytes decoded is counted as `unattributed`.
When any record was dead-lettered, a reason table lists the dead-lettered records
per contract and `Sr-Edge-Dlq-Reason` class, most first; pass that class to
`Replay.replay/1` as `reason:` once its cause is fixed. A node running a release
from before this table reports no reasons. Another table shows the pending, ack-pending and redelivered counts of each
edge-record durable and its stream's message count; for
`TELEMETRY_EDGE_RECORD_DLQ_V1_BULK` that count is the dead-letter depth. A
stream no node could read shows `unknown`, not 0. The counts start at zero when a gateway or core process starts.

An **Agent spool health** table above the contract rows lists each agent the
tracker knows, with its lane state (`Wedged - recovery required`,
`Admission paused`, `Health read failed`, `Unavailable`, `Ready`,
`Health not reported` for an agent build that sends no health sample, or
`Disconnected (last sample)`), its gaps (total and generation-qualified samples), unresolved
slots (including gaps), oldest unresolved age, and bytes charged against the
spool budget. An age that cannot be determined, for example because a gap lost
its timestamp, shows `unknown`, never 0. Wedged and paused agents are listed
first; the table shows 100 agents and states how many more there are.

While a candidate registry epoch waits to activate, the panel shows a notice
with the candidate's epoch and each blocker: a core node running another
catalog, a gateway that has not reported or has not installed the candidate,
or a node that did not answer. If the coordinator could not evaluate the
transition, the notice shows the error instead.

Core's health response reports pipeline state in its `edge_pipeline`
section: the active, candidate and draining epochs (an epoch row that fails
signature verification is named in `epochs.error`, never listed), the
transition's outcome and blockers, whether the issuer key is present, the
`awaiting_roll_forward` counts summed over every connected node (records
gateways withheld for any retryable reason, not only roll-forward, and records dead-lettered with reason
`awaiting_roll_forward`, per contract), the `dead_letters` summary (`held_messages`
from the latest `TELEMETRY_EDGE_RECORD_DLQ_V1_BULK` stream sample and `by_reason`
counts across nodes), and the `spools` summary (`unhealthy_agents` with active
spool conditions). A node that did not answer is named in
`awaiting_roll_forward.error` and `dead_letters.error` rather than counted as zero, and `overflow` is
`null` because no overflow counter exists yet.

### Settings

The spool budget, the sweep horizon and the late-admission window are set only by rows in
`platform.edge_pipeline_settings` (`ServiceRadar.Edge.PipelineSetting`), at
global, partition or agent scope. A
field left empty inherits from the wider scope, and a deployment with no rows
runs on the code defaults:

| Field | Default | Meaning |
| --- | --- | --- |
| `spool_max_bytes` | 1 GiB (minimum 64 MiB) | the agent spool byte budget, delivered in the agent config |
| `horizon_seconds` | 7 days | how far ahead core leases sweeps |
| `max_horizon_seconds` | 30 days (global row only) | ceiling on any horizon |
| `late_admission_max_age_seconds` | 14 days (global row only) | the oldest record core still publishes as late PRIMARY; an older late record is delivered as AUDIT |

The edge-record ledger (`platform.event_ledger`) is kept for at least the late
window plus the five-minute clock tolerance, so a late record that may already
have been applied is still recognised as a duplicate. Raising
`late_admission_max_age_seconds` lengthens that retention, and with it the
ledger's disk use. Rows pruned before the raise stay pruned:
`platform.edge_ledger_coverage.complete_since` records how far back the ledger
is complete, and a late record produced earlier than that (plus the tolerance)
is delivered as AUDIT rather than PRIMARY.

A late record reaches EventWriter with core's signed late-admission grant in the
`Sr-Edge-Late-Admission-Grant` header. EventWriter verifies that grant before it
stores the record, and refuses a late PRIMARY record whose authority a
certificate revocation has ended since the grant was issued. The ledger row a
late record claims records it: `admission` is `late`, and `late_produced_at`,
`late_publication`, `late_reason`, `late_grant_issuer_key_id` and
`late_gateway_id` hold its production time, core's decision and the gateway
that published it. Every other row is `admission = 'live'`.

There are no Helm values for these settings. The only pipeline sizes Helm
controls are the JetStream stream byte limits described under
[JetStream holds the record](#3-jetstream-holds-the-record).

### Metrics and alerts

Default-install core health checks (evaluated by the seeded
`core_health_check_unhealthy` stateful alert rule without Prometheus or
Alertmanager):

- `edge-agent-spool`: transitions to `unhealthy` when any connected agent
  reports `spool_unavailable`, `spool_wedged`, `spool_health_unavailable`,
  `spool_backpressure` or `spool_stuck` on its hello/heartbeat spool sample,
  and returns to `healthy` once all connected agent spools clear.
- `edge-record-dead-letters`: transitions to `unhealthy` when
  `TELEMETRY_EDGE_RECORD_DLQ_V1_BULK` holds any dead-lettered messages, and
  returns to `healthy` once a complete sample confirms the
  dead-letter stream is empty (`held_messages == 0`).

Agent (Prometheus exporter):

- `agent_edge_spool_unresolved_bytes` and
  `agent_edge_spool_oldest_unresolved_age_seconds`: the backlog not yet
  acknowledged.
- `agent_edge_spool_admission_paused`: 1 while producer admission is paused at
  the high-water mark.
- `agent_edge_spool_quarantined_records`, `agent_edge_spool_quarantined_bytes`,
  `agent_edge_spool_permanent_rejections_total` and
  `agent_edge_spool_dropped_records_total{reason}`: permanently rejected
  records.
- `agent_edge_record_grant_holds_total{producer}` and
  `agent_edge_record_dropped_samples_total{producer,reason}`.

Gateway and EventWriter:

- `serviceradar_agent_gateway_jetstream_puback_error_count`
- `serviceradar_agent_gateway_edge_record_non_authoritative_publication_count{publication}`
- `serviceradar_agent_gateway_status_retired_source_refused_count{source}`
- `serviceradar_event_writer_edge_record_dead_letter_count{contract,reason_class,result}`

Alerts in the chart's Prometheus rules:

| Alert | Fires when |
| --- | --- |
| `ServiceRadarAgentEdgeSpoolUnresolvedAge` | an agent spool holds an unresolved record older than 15 minutes |
| `ServiceRadarAgentEdgeSpoolBytes` | an agent spool holds more than 1 GiB of unresolved records |
| `ServiceRadarAgentGatewayPubAckErrors` | the gateway's edge publisher received PubAck errors |
| `ServiceRadarEdgeRecordConsumerLag` | the `EDGE_RECORD`, audit or recovery consumer has pending messages for 10 minutes |
| `ServiceRadarEdgeRecordBacklogPressure` | the primary or audit stream is above 80% of its size for 5 minutes (its owning durable is stuck) |
| `ServiceRadarEventWriterMessagesExpiredBeforeDelivery` | a stream discarded messages its EventWriter consumer never received |
| `ServiceRadarEdgeRecordDeadLettered` | records were dead-lettered in the last 15 minutes |
| `ServiceRadarEdgeRecordDeadLetterPublishFailed` | a dead-letter copy could not be stored |
| `ServiceRadarEdgeRecordDeadLetterFull` | the dead-letter stream is above 80% of its size |
| `ServiceRadarEdgeRecordSecurityQuarantine` | the security-quarantine stream holds any record |
| `ServiceRadarEdgeRecordSecurityQuarantineFull` | the security-quarantine stream is above 80% of its size |

## Upgrading

The pipeline became the only path for agent data in v1.4.102:

- **It is always on.** The chart refuses to render while any `edgeRecords` key
  is set, including an empty one. Delete the block, along with any
  `edge_record_sender` producer opt-ins in agent configs. Installs that never
  set `edgeRecords` need no change.
- **Upgrade agents with the platform.** An older agent still sends its data on
  the status path, which the gateway refuses. Until the agent is upgraded, that
  data is counted and shown as `agent_upgrade_pending`, but not stored; the
  agent is told it was not received, so it keeps the data and retries. Check the
  readiness report before and after the upgrade.
- **The issuer key moves into CNPG.** Core imports the existing
  `edge-issuer-seed` once on first start. Installs that set
  `secrets.autoGenerate: false` and supplied their own seed get a new key.
- **NATS hub sessions reconnect once.** On the first upgrade, core moves each
  NATS session, including edge leaf connections, to the current certificate
  grant, in batches.
- Rolling back across this release is not supported.

Installs that ran the earlier opt-in pipeline with a hand-written registry
should follow
[Upgrading from the static registry](./data-pipeline.md#upgrading-from-the-static-registry).

## Troubleshooting

The NATS commands below run in the tools pod:

```bash
kubectl -n <namespace> exec deploy/serviceradar-tools -- \
  nats --context serviceradar stream info TELEMETRY_EDGE_RECORD_V1_BULK
```

### Records are not arriving

1. Open the readiness report. Any condition on the agent explains why it is off
   the pipeline. The [cluster status panel](#cluster-status-panel) shows which
   stage a contract's records stop at.
2. On the agent, check `agent_edge_record_grant_holds_total`. If it grows, the
   agent has no grant: look for `partition_not_found`, or confirm the agent has
   fetched a config since core started.
3. Check that records reach JetStream:
   `nats stream info TELEMETRY_EDGE_RECORD_V1_BULK` (message count and last
   sequence should move), and that EventWriter keeps up:
   `nats consumer report TELEMETRY_EDGE_RECORD_V1_BULK`.
4. Check the agent log for `Edge record sender run failed` and
   `Edge record gateway rejected records permanently`, which names the
   rejection code.
5. Check the gateway log for `edge record stream ended before lane_open_ack`.
   The agent sends nothing on a lane until the gateway acks it, so each such
   stream delivered nothing. The line names the agent, the lane once known,
   how long the stream waited, the step it stopped in (`awaiting_lane_open`
   means the agent's `lane_open` never reached the gateway) and the reason
   (`timeout` for an expired deadline). The gateway also emits it as the
   `[:serviceradar, :agent_gateway, :edge_record, :lane_open_unacknowledged]`
   telemetry event.

### The agent spool keeps growing

- `agent_edge_spool_unresolved_bytes` rising with no sender progress means the
  agent cannot deliver: check its gateway connection and the sender log lines
  above.
- `agent_edge_spool_admission_paused` at 1 means producers are being held at
  the high-water mark or a configured budget was refused. Check for
  `Refused edge spool budget from config` and correct the runtime setting. With
  valid configuration, ordinary admission resumes at the low-water mark after
  enough storage is reclaimed.
- `Edge spool lane wedged; recovery coverage required; delivery cannot cross this generation gap`
  in the agent log, or `spool_wedged` in the readiness report, means an
  interrupted append left an allocated slot the lane cannot resolve past. At
  startup the agent also logs `Edge spool restart slot requires recovery coverage`
  for each such slot (the first 32, then a total). Retained records stay on disk
  until recovery coverage exists; see [Restarts](#restarts).
  Gap sequences belong to their reported generation and lane; never combine
  sequence numbers from different generations.
- A lane stuck at one sequence is capped by the first record the gateway
  withholds. The log line `Edge record sender could not obtain delivery grants`
  means records under a lapsed grant are waiting for a delivery grant.
- `ServiceRadarAgentGatewayPubAckErrors` means the gateway cannot store records:
  check `nats stream info TELEMETRY_EDGE_RECORD_V1_BULK` for a full or
  unavailable stream.

### The dead-letter stream is not empty

1. `nats stream info TELEMETRY_EDGE_RECORD_DLQ_V1_BULK` shows how many records
   are held.
2. List them with `Replay.list/1` (above) and read each entry's failure map:
   the `Sr-Edge-Dlq-Reason` and `Sr-Edge-Dlq-Reason-Detail` headers appear
   there as `"reason"` and `"reason-detail"` (the EventWriter log names them
   `reason=` and `reason_detail=`).
3. Fix the cause, then run `Replay.replay/1` (with `reason:` to replay only
   that cause's records). Records that fail again return to
   the dead-letter stream. An entry that reports `:source_duplicate` stayed in
   the dead-letter stream unreplayed; run the replay again after the source
   stream's duplicate window has passed.

### An agent shows agent_upgrade_pending

The agent runs a build from before the cutover. `refused_statuses` in the
condition's detail shows which data families the gateway has refused from it.
Upgrade the agent through the agent release rollout (see
[Agent Release Management](./agent-release-management.md)) or, for a container,
its image.

The refusal counts live in memory in core's agent tracker and are not reset by
the upgrade itself. They are cleared when the agent drops out of the tracker
(not seen for 24 hours) or the core node restarts, so the condition can remain
for a while after a successful upgrade. Check that `version` shows the new
build and that `last_refused_at` stops advancing.
