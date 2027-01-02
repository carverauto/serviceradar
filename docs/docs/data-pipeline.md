---
title: Data Pipeline
---

# Data Pipeline

ServiceRadar uses two primary data paths:

- Agent ingestion (durable edge records and ephemeral status summaries) via mTLS gRPC to `agent-gateway`
- Bulk telemetry ingestion via NATS JetStream. The Rust telemetry writer (`rust/telemetry-writer`, `serviceradar-telemetry-writer`) is the sole live JetStream telemetry writer (Elixir EventWriter ingestion is retired) and persists logs, events, and the other telemetry datasets in CNPG, or in StarRocks when it is enabled. NetFlow and exposure intelligence are stored only in StarRocks; see [NetFlow](./netflow.md#flow-storage-and-delivery).

This page is intentionally high-level. It focuses on the mental model and the moving parts you will see when debugging.

## NATS JetStream (Bulk Ingestion)

Bulk collectors publish to NATS JetStream. The most common stream is `events`.

```mermaid
flowchart LR
  subgraph Collectors["Collectors (in-cluster or edge-adjacent)"]
    Syslog["Syslog gateway"]
    Netflow["NetFlow collector (Rust)"]
    Trapd["SNMP trap receiver"]
    Gnmi["gNMI collector (Rust)"]
  end

  NATS["NATS JetStream"]

  Core["Rust telemetry writer"]

  CNPG["CNPG\n(Postgres + Timescale + AGE)"]

  Warehouse["StarRocks\n(flows; all telemetry when enabled)"]

  Syslog -->|"logs.normalized.syslog"| NATS
  Trapd -->|"traps.snmp.v1.>"| NATS
  Netflow -->|"flows.raw.>"| NATS
  Gnmi -->|"metrics.v1.b*.gnmi.>, metrics.optical.dom, events.ocsf.gnmi.>"| NATS

  NATS -->|"logs.normalized.syslog, traps.snmp.v1.>, logs.otel, events.ocsf.gnmi.>"| Core
  NATS -->|"flows.raw.>, metrics.v1.b*.gnmi.>"| Core
  Core -->|"logs, metrics (when StarRocks off)"| CNPG
  Core -->|"flows; logs, metrics (when StarRocks on)"| Warehouse
```

Core keeps current routing and switching inventory in CNPG and tracks BFD flap
windows during snapshot ingest. Core publishes `MetricBatch` protobufs on
`metrics.routing.{bgp,igp,bfd}`. The `routing.bgp.updates_in` and
`routing.bgp.updates_out` metrics are cumulative monotonic 64-bit sums.
Core publishes routing state changes as OCSF class 4001 JSON on
`events.ocsf.routing.v1`. The Rust telemetry writer persists both to
StarRocks when enabled or CNPG otherwise.

Syslog arrives as OTLP protobuf. Trapd sends zstd-compressed OTLP protobuf
to the dedicated `SNMP_TRAPS` work queue. The Rust telemetry writer reads
both streams and writes logs to StarRocks when enabled or to CNPG otherwise.
[Flows](./netflow.md#flow-storage-and-delivery) always require StarRocks.
The writer evaluates log promotion rules once per record using a stable
identity derived from the JetStream message. Event and telemetry row IDs use
RFC 9562 UUIDv7 (time-ordered 48-bit millisecond timestamp prefix plus a
deterministic SHA-256 seed suffix in `rust/telemetry-writer/src/transforms/ids.rs`)
so JetStream redeliveries produce the same ID for idempotent deduplication while
preserving time-ordered storage locality in CNPG and StarRocks. Producers that
already emit a valid UUIDv7 `"id"` on OCSF events have that ID preserved
verbatim by the Rust telemetry writer.

PostgreSQL text and jsonb cannot hold a NUL character (U+0000). The field
determines what to search for in stored text and JSON.

- **Search for U+FFFD** in log and OCSF event fields, including log attributes,
  except for the JSON text listed below. Use U+FFFD in plain text fields of
  OpenTelemetry traces and metrics, such as service, span and metric names.
  Alert rules use the same character. The Rust telemetry writer replaces NUL with U+FFFD
  in keys and values. Keys that become equal in one object collapse to one.
- **Search for the six characters `\u0000`** in fields encoded as JSON text
  before storage. These include trace attributes, resource attributes and
  scope attributes on traces, span events and links, and metric point
  attributes. A log body that is an object or a list also keeps the escape,
  as does the message of an event promoted from that log. Escape the backslash
  where the search syntax requires it. PostgreSQL refuses to cast JSON text
  containing an escaped NUL to jsonb.

This covers logs, OpenTelemetry traces and metrics, events on the general event
stream, PowerDNS events, events promoted from logs, AXIS MQTT events, BMP route
and peer events, SIEM and analytics signals, Falco events, and Trivy reports
with their findings. NUL replacement leaves a literal `\u0000` sent as
ordinary text unchanged.

Log redaction takes precedence. If a log attribute named `key` has a string
value containing NUL or U+FFFD, the logs consumer stores `[REDACTED]` for
the entire value, even when the sender supplied U+FFFD intentionally.
U+FFFD alone does not trigger redaction under other attribute names.

For OCSF events, `raw_data` defaults to the received JSON text or, for
[protobuf collector events](#plugin-and-native-add-on-telemetry), a JSON
representation of the decoded fields. If a decoded key or value contains NUL,
the Rust telemetry writer stores the cleaned JSON, so spacing and key order can
change. When the producer supplies `raw_data` text on the general event stream
or for PowerDNS, the Rust telemetry writer keeps that text with NUL replaced.
It stores a binary
BMP payload as Base64 if it contains NUL or is invalid UTF-8. Events promoted
from logs and anomaly findings have no `raw_data`.

Every durable agent data family travels only as edge records: the agent spools
each record to disk, `agent-gateway` verifies it and stores it in JetStream (or
rejects it permanently, and the agent quarantines it locally), and the Rust
telemetry writer projects each primary-stream record once (handing CNPG
control-plane state updates off to Core's `STATE_V1` owners). The agent status RPCs (`PushStatus`,
`StreamStatus`) carry only ephemeral status summaries (see
[What stays on the status RPCs](./durable-edge-records.md#what-stays-on-the-status-rpcs)),
and the gateway refuses and counts any durable data an older agent still sends
there. A producer emits records only
under the standing grant core issues for its contract, and holds its data
rather than falling back when it has none. The guarantee, grants, hold rules,
dead-lettering, readiness conditions and troubleshooting are described in
[Durable Edge Records](./durable-edge-records.md). The rest of this section is
how each family is projected.

Sysmon, SNMP, ICMP, netperf and MTR scalar metrics and the periodic sweep summary
share the `serviceradar.metrics.batch` grant. Each producer keeps its own queue
or pending-item state. Full MTR traces, from agent-scheduled checks and from a
sweep group's `mtr` mode, use the `serviceradar.mtr.scheduled_trace` version 1
grant and are projected by `ServiceRadar.Edge.Projectors.ScheduledMtrTrace`
(see [Network Sweeps](./network-sweeps.md)). Results of a sweep group the agent
runs from its own config, and the metric batch on each of those results
chunks, are spooled together under the `serviceradar.sweep.unleased_results`
version 1 and metrics grants. A leased sweep group emits observation batches
from its lease instead. A results response that cannot form the typed batch,
or whose first record the spool refuses permanently, is dropped and counted.
The agent splits a metrics batch into records of at most 512 KiB; a single
metric point that no record can hold is dropped and counted. An unleased sweep results
record is split by halving the host list so it stays within that grant's row
ceiling and 512 KiB. Core republishes the metric records onto the
`metrics.sysmon.>`, `metrics.snmp.>`, `metrics.icmp.>`, `metrics.rperf.>`,
`metrics.mtr.>` and `metrics.sweep.>` subjects. For SNMP batches,
`ServiceRadar.Edge.MetricsBatchProjection` routes sensor readings to
`metrics.hardware.sensors`, resource utilization and entity presence to
`metrics.hardware.resources`, and transceiver readings to
`metrics.optical.dom`. Only the remaining metrics go to `metrics.snmp.>`.
The DOM subject also carries [gNMI transceiver readings](./gnmi.md#otel-aligned-binary-metricbatch).

That same spool carries flow-attribution windows and OTLP relay frames, under
the `serviceradar.netprobe.flow_attribution` version 1 and
`serviceradar.otlp.relay` version 1 grants. An OTLP relay record larger than
the 512 KiB edge-record cap is skipped, counted and acked. The add-on is acked
only after every other record of its frames is in the spool. Core republishes
a flow-attribution record through the observation publish, and an OTLP relay
record onto `otel.traces.raw`, `logs.otel`, `otel.metrics.raw`, and
`otel.metrics.derived`. Payload rules are the comments on
`FlowAttributionEventBatch` and `OtlpRelayFrame`. The publish rules are
`ServiceRadar.Edge.Projectors.FlowAttribution` and
`ServiceRadar.Edge.Projectors.OtlpRelay`.

### AXIS camera events

With [native MQTT enabled](./helm-configuration.md#native-nats-mqtt), JetStream
captures `mqtt.events.>` in `MQTT_EVENTS`. The stream discards the oldest
messages at its size limit and expires messages after 24 hours.

Publish AXIS events to `mqtt/events/axis/<site>/<camera_id>/<topic>`.
Camera clients can publish only under their assigned vendor and site and
cannot subscribe. NATS maps the MQTT topic to the JetStream subject
`mqtt.events.axis.<site>.<camera_id>.<topic>`.

Each JSON object needs a nonblank `topic` and an object for `message.data`.
`message.source` may be absent, as in radar alarms, but must be an object when
present. If the payload lacks a usable `timestamp`,
the Rust telemetry writer uses the JetStream publication time. It drops malformed envelopes,
subjects for other vendors, and events with neither timestamp.

Look for OCSF Event Log Activity records with `log_provider=axis-camera` and
`log_name=mqtt_events`. To resolve `device.uid`, the Rust telemetry writer tries the
AXIS hardware serial, MAC address, camera integration ID and active inventory
IP address in that order. It skips ambiguous matches. If no match resolves,
the event keeps `axis:<serial>` or, when the serial is absent, `axis:<camera_id>`.

### Native add-on record relay

Core supports the `serviceradar.addon.record` contract. To enable delivery,
approve `record-relay:v1` on the add-on package and run an add-on that
advertises it on an agent with relay support. Every agent assigned that package
receives the approval. A manifest declaration alone leaves the relay disabled.

Each relayed record is sent as one `AddonRecordV1` record
from `proto/edge/v1/addon_record.proto`, carrying the add-on ID, version and
instance the agent ran, the add-on's seq, and the opaque payload. The instance
is the assignment ID, with the add-on ID as the fallback when no assignment ID
is available. The agent acknowledges records cumulatively after appending
them to its durable edge spool. A record the current grant cannot carry stays
unacknowledged in the add-on's durable spool.
Core publishes the payload unmodified on `addons.records.<addon_id>.v1` in the
core-owned `ADDON_RECORDS` stream, with `Sr-Agent-Id`, `Sr-Addon-Id`,
`Sr-Addon-Version` and `Sr-Addon-Instance` headers and `Nats-Msg-Id`
`<addon_id>:<agent_id>:<instance>:<seq>`. Core requires a PubAck from
`ADDON_RECORDS` before committing the record to the ledger and skips
publication on replays already in the ledger.

Consumers should use `seq` to restore order within each add-on instance on
each agent and deduplicate publications that recur outside JetStream's
duplicate window. The stream retains records for up to seven days and evicts
the oldest records when it reaches its size cap. See the
[Helm configuration](./helm-configuration.md) for sizing.

The Helm chart grants external consumers access to `ADDON_RECORDS` through
`addonRecords.consumers`. By default, the chart denies built-in static NATS
users from publishing JetStream requests that directly address the add-on
record streams or publishing returns. It also restricts subscriptions to
return deliveries, including the coordinator's pull inbox and the stored
return subject. Core, the operator tools pod and the
legacy organization-wide `O=ServiceRadar` certificate retain their existing
grants. Core-managed edge leaf credentials are outside the chart's static
user configuration.

Each entry renders a static NATS user for a client certificate whose subject is
`CN=<identity>,OU=Kubernetes,O=ServiceRadar,L=San Francisco,ST=CA,C=US`,
issued by the deployment's NATS CA:

- `identity` is a unique certificate CN of up to 64 lowercase letters, digits
  and hyphens, beginning with a letter or digit. The chart reserves its own
  certificate CNs (such as `serviceradar-nats`) and identities whose inboxes
  overlap built-in inboxes (such as `serviceradar` or `media-worker`).
- `addons` is a non-empty list of add-on IDs whose records the identity reads.
  Each ID is a string of up to 128 lowercase letters, digits, hyphens and
  underscores, beginning with a letter or digit. For each add-on, the client
  may create, inspect, pull from, acknowledge and delete one pull consumer
  named `<identity>_<addon_id>`, filtered to
  `addons.records.<addon_id>.v1`. Its client creates the consumer by stream
  name through the JetStream API's filtered create, then binds it with consumer
  info; it is granted no account or stream info.
- `returns`: a boolean, default false. `true` also lets it publish
  `addons.returns.<addon_id>.v1` for those add-ons (`record-return:v1`).
  Check the JetStream publish acknowledgment for errors such as a full stream.

Omitting `addonRecords.consumers`, setting it to `null` or using an empty list
configures no consumers. Helm rejects any other non-list value or entry that
violates the rules above. The NATS client must use the inbox prefix
`_INBOX.<identity>`. If it uses another prefix, the broker denies the reply
subscription and JetStream requests time out. With
`nats.certificateAuthorization` on, core also has to
adopt the certificate, like any other client, and removing an entry does not
revoke a certificate core has already adopted with that entry's permissions:
revoke the certificate as well.

### Plugin and native add-on telemetry

The agent host stamps the producing assignment or add-on into each
`serviceradar.telemetry.batch` batch. Plugins and add-ons never hold a contract
of their own. Core republishes attested `serviceradar_metrics` records onto
`metrics.timeseries.>` and accepts discovery records only from native add-ons.

For OCSF events and single OTel logs, the agent converts local plugin SDK
objects to OTLP `KeyValueList` protobuf before sizing or spooling the batch.
Native producers can supply the encoded fields directly. Core adds the
authenticated agent and partition and publishes each record separately.
The Rust writer requires the same protobuf message on ordinary and
block-routed subjects and rejects JSON on both. For example, the writer
and correlation subscriber decode `signals.analytics.predictions.v1.b017.edge.example`
as an edge anomaly verdict.

| Record | Ordinary subject | Protobuf message |
| --- | --- | --- |
| Edge anomaly verdict | `signals.analytics.predictions.edge.>` | OTLP `KeyValueList` |
| Native add-on DNS Activity (class 4003) | `pdns.ocsf` | OTLP `KeyValueList` |
| Other OCSF events, including plugin DNS events | `events.ocsf.collector.v1` | OTLP `KeyValueList` |
| Single add-on log | `logs.otel.addon` | OTLP `ExportLogsServiceRequest` |
| Single plugin log | `logs.otel.plugin` | OTLP `ExportLogsServiceRequest` |

See [telemetry writer projection](./durable-edge-records.md#4-eventwriter-projects-the-record)
for acknowledgment and retry behavior.

Wasm plugin results use the `serviceradar.plugin_results.batch` contract.
The agent groups check results by host-stamped provenance. Core rebuilds
the payload and status for each `submit_result` call and ingests it through
`ServiceRadar.Observability.PluginResultIngestor`, so per-assignment service
identity and the registered platform handlers apply. On the same contract,
`ServiceRadar.Edge.Projectors.WasmPluginResult` routes
[streamed camera inventory](./wasm-plugins.md#streaming-inventory-descriptor-batches-emit_inventory_batch)
directly to `ServiceRadar.Camera.InventoryIngestor` after applying
`ServiceRadar.Camera.StreamAddressReduction`.

Mapper discovery (devices, interfaces, topology), netprobe discovery, and
integration sync pages use the `serviceradar.mapper.devices.batch`,
`serviceradar.mapper.interfaces.batch`, `serviceradar.mapper.topology.batch`,
`serviceradar.netprobe.discovery.batch` and `serviceradar.sync.page.batch`
contracts. The agent converts its update payloads into the typed batches of
`proto/edge/v1/json_producer_batches.proto`; core rebuilds those payloads and
hands them to the sync ingestion pipeline (devices, netprobe and sync pages)
or `MapperResultsIngestor` (interfaces and topology), so the DIRE run ledgers,
incomplete-run population guard and conflicting-identity refusal apply. A
sync page the spool refuses fails its run. The projection rules are the
discovery projectors under `ServiceRadar.Edge.Projectors`.

Mapper sends switching inventory and routing state as separate per-device
[snapshot records](./durable-edge-records.md#supported-data-families).
If the discovery spool temporarily refuses a snapshot, the agent retries
that generation before reading newer snapshots of the same kind. Core routes
the payloads to `L2Inventory.SnapshotStore` and `Routing.SnapshotIngestor`,
respectively.

Workload identity snapshots ride the
`serviceradar.workload_identity.snapshot` contract. The agent holds at most one
built snapshot until the spool admits all of its records, and spools the file
again only when its content changes. Core writes the snapshot through
`ServiceRadar.WorkloadIdentity.persist_snapshot/1`
(`ServiceRadar.Edge.Projectors.WorkloadIdentity`).

Kubernetes public endpoint snapshots use the
`serviceradar.k8s.public_endpoints.snapshot` contract. The agent holds at most
one pending snapshot when the spool refuses it and skips polling the k8s
inventory service until that record is admitted. Core writes the snapshot
through `ServiceRadar.EventWriter.Processors.K8sPublicEndpoints`. It refuses a
malformed snapshot, one that does not match the agent's cluster binding, and
one whose network scope has no partition. The projection rules are
`ServiceRadar.Edge.Projectors.K8sPublicEndpoints`.

Endpoint inventory scans use the `serviceradar.endpoint_inventory.scan`
contract. Each changed scan or `not_scanned` report becomes one
`EndpointInventoryScanPayloadV1` record. The agent holds at most one pending
record and pauses polling until the spool admits it. A scan that cannot form a
record within the body bound, or that the spool refuses, is dropped once and
its upload marked failed. Core ingests it through `EndpointInventoryIngestor`.
The projection rules are `ServiceRadar.Edge.Projectors.EndpointInventory`.

Bumblebee scans use the `serviceradar.bumblebee.scan` contract. Each scan the
agent reads from the spool file is sent as one `BumblebeeScanPayloadV1` record
from `proto/edge/v1/bumblebee.proto`. An unchanged scan is re-sent every 15
minutes so core can re-resolve its device. While one scan waits for spool
admission, the agent stops polling the bumblebee spool. Core feeds the scan to
`BumblebeeIngestor`. The projection rules are
`ServiceRadar.Edge.Projectors.BumblebeeScan`.

## Durable Edge-Record Pipeline

The edge-record pipeline described above is always on. It has no switch in
Helm, in the environment or in CNPG, and Docker Compose and hosted installs run
it with no extra configuration. Core derives the contract registry from the
release's contract catalog and signs each registry epoch with its edge issuer
key, both kept in CNPG; derived epochs are numbered from 1,000,000. Agents always
run the sender and spool.

See [Durable Edge Records](./durable-edge-records.md) for how the pipeline
works, how to operate it, and how to troubleshoot it.

### Upgrading from the static registry

Earlier releases ran the pipeline only when the Helm `edgeRecords` values
turned it on, with a hand-written contract registry. The release that made it
always on removed those values. A render that still sets any `edgeRecords`
key fails with:

```text
edgeRecords was removed: the durable edge-record pipeline is always on and
core derives its contract registry. Delete the edgeRecords block from your
values.
```

Installs that never set `edgeRecords` need no change. Installs that did:

1. Optional drain, on the old release. Records spooled under the hand-written
   registry carry an epoch below 1,000,000. After the upgrade the gateway
   rejects each one permanently as `static_registry_epoch`, counts it, and the
   agent quarantines it; it never blocks a lane. To deliver that backlog
   instead, turn sweep leasing off for each participating agent while still on
   the old release. That revokes the agents' grants, so producers return to the
   status path. Wait until every agent's `agent_edge_spool_unresolved_bytes`
   gauge reaches zero.
2. Delete the `edgeRecords` block from your values, including any copy in an
   Argo CD `valuesObject` or a values file layered on top.
3. Upgrade core and every gateway, then the agents.
4. Confirm that the first derived epoch is active, that agents hold their
   grants again, and that the agents' spools drain.

Core imports the issuer seed the chart's secret generator created
(`edge-issuer-seed`) on its first boot, so grants and epochs signed with that
key keep verifying. Rolling back across this release is not supported: the
same release removes the legacy status path, and records spooled under derived
epochs would be withheld by an older gateway.

## Zero-Allocation JetStream Push Publisher (rust/jetstream-push)

Rust bulk collectors (`serviceradar-gnmi-collector`, `serviceradar-bmp-collector`,
`serviceradar-flow-collector`, `serviceradar-otel`, the Flowgger syslog input
in `serviceradar-log-collector`, and `correlation-engine`)
share the `rust/jetstream-push` crate for high-throughput JetStream publishing.

Flowgger hands each encoded batch to `PushClient` without copying the payload.
Its allocation check covers the caller publishing prepared batches after
warm-up. Parsing and batch preparation are outside that measurement.

Each collector worker pins a `jetstream_push::Publisher` to a single OS thread
running a Tokio `current_thread` `LocalSet` and a single TCP/mTLS socket to
NATS. Producers submit payloads through bounded per-worker channels or directly
on the worker `LocalSet` using zero-allocation slot and slice APIs:

- **`enqueue` / `enqueue_slice`**: Submits pre-encoded telemetry frames into a
  power-of-two `SlotTable` with O(1) waker tracking and 1-turn FIFO write
  coalescing, avoiding per-message heap allocations on the steady-state hot path.
- **`enqueue_with_headers`**: Zero-allocation extra-header slice API used by
  collectors that attach per-batch routing or schema headers (such as
  `Content-Type`, `Sr-Otlp-Signal`, `Sr-Ingest-Identity`, and `Sr-Device-Id` in
  `rust/otel`, or `Content-Type: application/x-serviceradar-flow-batch-v1` in
  `rust/flow-collector`).
- **Connection handling and recovery**: The shared `PushClient` worker
  handles keepalives and reconnects automatically on transport and protocol
  errors, cancelling outstanding publish tickets before reconnecting so the new
  connection can reuse their slots. Each DNS lookup has its own
  `connect_timeout` budget. When using `Publisher` directly, designate one
  clone to poll `drive_idle` between batches and call `reconnect` after a
  disconnect. Keep outstanding tickets with the publisher that issued them
  or one of its clones.
- **Backpressure**: On `QueueFull`, keep polling outstanding tickets while
  awaiting `wait_capacity`, then retry the enqueue. Even a completed ticket
  holds its slot until you collect the result with `poll_ack` or `wait_ack`
  or cancel the ticket. Cancellation frees the slot but leaves queued writes
  intact. The bounded write queue can therefore fill even with no tickets
  in flight. Reuse the same `Nats-Msg-Id` when retrying an unconfirmed publish
  so JetStream can deduplicate it within the stream's duplicate window.
- **Preserved durability and security invariants**: Requires a `PubAck` with a
  positive sequence number and enforces `Nats-Msg-Id` deduplication
  (`IngressIdGenerator`), `Nats-Expected-Stream` verification,
  `Resumption::disabled()` TLS/mTLS with STARTTLS plaintext injection guards,
  and automatic stream recovery.
- **Control-plane separation**: Non-publish paths (NATS KV watches, request-reply
  credential redemption, and JetStream pull consumers such as RUM policy
  watches or correlation subscribers) continue using `async_nats::Client`.
- **Trap collector (`rust/trapd`)**: `trapd` retains its per-block
  `FuturesUnordered` publisher backed by a persistent local `DiskSpool` to
  guarantee SNMP Inform acknowledgement bounds and disk-backed replay.

For gNMI collector ingestion details, see
[gNMI Streaming Telemetry](./gnmi.md).

## Data Service (datasvc)

`datasvc` is a gRPC service (port `50057`) that fronts the platform's NATS-backed
key-value and object stores. Other components use it for shared configuration and
state -- for example, the KV bucket `serviceradar-datasvc` holds rule definitions
and runtime settings, and the object store carries larger payloads. Routing this
state through one service keeps NATS KV/object access consistent and avoids
components manipulating JetStream buckets directly.
The exception is Zen rule bundles: core also writes each bundle to the NATS
key-value bucket `serviceradar-zen-rules`, and the log collector reads and
watches that bucket directly when its configuration has a `[rules.nats]`
section, as the Helm chart renders it.

## CNPG (System Of Record)

CNPG is the system of record for inventory, telemetry, and analytics (Timescale hypertables and AGE graph features are enabled in the cluster).

An optional StarRocks warehouse (off by default) can hold migrated telemetry
history -- flows, scalar metrics, logs, event history, and further append-only
datasets, including [BMP routing events](./bgp-routing.md#bmp-ingest).
The BMP table and retention contract is in `k8s/starrocks/README.md`. CNPG
remains the system of record for inventory,
configuration, credentials and current alert state. Each telemetry dataset is
written only to the store it is read from, never to both: with the warehouse
enabled (`analytics.starrocks.enabled`, the only switch), scalar metrics, MTR,
OTel metrics and traces, BMP routing events, logs and event history are stored
there only; without it, in CNPG only. Flows are stored only in StarRocks and are
never written to CNPG. Without the warehouse
they are not stored, and `in:flows` and the NetFlow dashboard are refused. See
[NetFlow](./netflow.md#flow-storage-and-delivery) and
[Helm Deployment and Configuration](./helm-configuration.md) for the chart
values and where the warehouse install is documented.

Querying happens through the web UI and SRQL, which is embedded in `web-ng`.
