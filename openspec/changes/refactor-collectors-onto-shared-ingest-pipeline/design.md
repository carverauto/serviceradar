# Design: collectors on a shared ingest pipeline

## Context

What exists on `staging` when this is written:

| Collector | Source | Receives | Publishes | Format |
| --- | --- | --- | --- | --- |
| Syslog | `rust/flowgger` in `rust/log-collector` | UDP, TCP, TLS | `logs.normalized.syslog` | OTLP protobuf |
| OTLP | `rust/otel` in `rust/log-collector` | gRPC and HTTP | `logs.otel`, `otel.traces.raw`, `otel.metrics.raw` | OTLP protobuf chunks |
| SNMP traps | `rust/trapd` | tokio UDP | `traps.snmp.v1.*.*` | zstd-compressed OTLP protobuf |
| Flows | `rust/flow-collector` | tokio UDP, IPFIX over TCP/TLS | `flows.raw.*` | protobuf |
| BMP | `rust/bmp-collector` | TCP | `arancini.updates.>`, `arancini.peers.>`, `arancini.routers.>` | binary |

Every collector is Rust. None reads NATS key-value directly: the only reader of
rule bundles is the log collector, through datasvc gRPC
(`rust/log-collector/src/rules.rs`), behind store-agnostic `Connector` and
`Session` traits. `rust/zen-normalize` already holds compile, apply, bundle
parsing and activation, with no transport dependency.

Collector output remains binary at startup, with or without configured rules.
Internal application logs use their own subjects and rule bindings.

## Goals / Non-Goals

Goals:
- One way for any collector, in the cluster or at the edge, to get its rules.
- No Zen in core for data a collector produced.
- One implementation of receive, rules and publish, each used by every collector
  that needs it.
- No JSON encode in a collector followed by a JSON decode in core.

Non-goals:
- Changing what the rules do.
- Moving Falco or the agent-relayed OTLP path.
- Stream sharding; that stays in `partition-log-ingestion`.
- Removing Zen from core for `logs.internal.*`.

## Decisions

### 1. Rule bundles live in a dedicated NATS key-value bucket

Core writes each bundle to a bucket that holds nothing else, under the key it
uses today (`zen/rulesets/<stream>/<subject>.json`). The bundle format, its
schema marker and its digest do not change.

A dedicated bucket is required, not a convenience. The datasvc bucket also
holds agent configuration, and a NATS permission applies to a whole bucket's
subject space. Collectors get read access to the rules bucket and
nothing else.

Core writes the bucket through its own NATS connection. Per-rule keys and the
index that `ZenRuleSync` also writes for other consumers stay where they are
until those consumers are identified and moved; this change moves only the
bundles collectors read.

Alternatives considered:
- *Proxy rule reads through the agent or agent gateway.* Works, but adds a
  request path and a failure mode to two services to deliver a file NATS can
  already replicate.
- *Keep datasvc and expose it to the edge.* Rejected: it widens the edge's
  reach into the control plane.

### 2. The collector reads the bucket over its existing NATS connection

A new implementation of the existing `Connector`/`Session` traits reads and
watches the bucket. `follow()` keeps its behaviour: fetch on every connect,
then watch; bounded request time; backoff between 1 and 30 seconds; the active
ruleset stays in use and is reported stale while the store is unreachable.

### 3. Edge collectors read the hub bucket through the leaf

An edge collector connects only to its local leaf. A leaf connection carries
JetStream API traffic to the hub, so the collector reads and watches the hub's
rules bucket by addressing the hub's JetStream domain. No mirror, source or
other replication is set up, and the leaf holds no copy of the rules.

Consequences:

- **The hub needs a JetStream domain name.** The packaged hub, Helm and
  Compose use `domain: hub`. A collector on a leaf targets `hub` for rule
  reads and its site domain for local stream management.
- **Disconnected operation is in memory only.** A collector that is running
  when the site loses the hub keeps applying its active ruleset and reports it
  as possibly stale, as it does today. A collector that starts while the site
  is disconnected has no ruleset and passes records through (decision 4) until
  the leaf reconnects.

An earlier draft mirrored the bucket into each leaf's domain to keep rules
across a collector restart while disconnected. That was dropped: it adds
replication to configure and monitor on every site for a case pass-through
already handles.

A two-broker test in `rust/log-collector/src/rules/tests/nats/leaf.rs`
covers the scoped read, a live change, the stale ruleset during a hub outage,
startup during that outage and both readers receiving changes after reconnect.
A separate synthetic upgrade check retained stored messages and the durable
consumer's pending work across the addition of the hub domain. Tasks 2.1, 2.2
and 2.5 still require verification on a deployed managed leaf and hub.

### 4. Built-in mapping before the first rule bundle

The collector always publishes OTLP on `logs.normalized.syslog` with the
schema header. With an active ruleset it applies the rules and sets
`Sr-Ruleset-Id` to the digest. Without one it uses the built-in mapping and
omits that header. Both paths preserve transport provenance.

A batch closes before the digest changes. The Rust telemetry writer accepts
the collector's normalized columns based on the protected subject and
schema. The chart maps the log collector certificate to that exact grant.
Compose uses a separate scoped credential in the platform account.
This amends the binary contract of `accelerate-log-ingestion`.

### 5. Core runs no rules on collector data

The Rust telemetry writer accepts normalized protobuf on the syslog subject
and compressed protobuf on the trap subject. Only the collector applies
syslog rules. Internal application subjects retain their own normalization.

### 6. Shared crates

Three library crates, each usable without the others:

- **receive**: the receive backends from `add-zero-copy-log-receivers`
  (batched UDP and async TCP as the portable baseline; io_uring and AF_XDP as
  explicit, verified options) behind one interface that hands out leased
  buffers.
- **rules**: grows from `rust/zen-normalize`. Adds the NATS key-value
  `Connector`, and moves `follow()` out of `rust/log-collector` so any
  collector can follow a bundle.
- **publish**: the batch builder and NATS output now inside
  `rust/flowgger` (close by count, bytes or age; never mix rulesets in a batch;
  retry the same bytes with the same message ID).

A collector keeps its protocol parser and its record-to-column mapping.

### 7. Order of work

Each step ships on its own and is measured before and after.

1. Rules bucket, NATS reader, edge read through the leaf. Syslog uses them. One release
   later, the collector's datasvc reader and role are removed. Core stops
   writing bundles to datasvc once no consumer reads bundles from datasvc, and
   not before one release after the NATS reader ships.
2. Apply the built-in mapping until the first ruleset arrives. Reject
   retired syslog and trap subjects at the writer.
3. Extract the publish and rules crates from the log collector.
4. Apply configured OTLP log rules in the collector.
5. Trap daemon: defined by `add-snmp-trap-engine-and-mib-library`. It publishes
   finished records through the publish crate and runs no rules.
6. BMP collector: preserve the Arancini subject partition and publish each route
   update as the unpacked `Update` from `update.capnp` (with backwards-compatible
   optional-attribute presence flags appended at `@31..@40`), so the Rust
   telemetry writer can borrow fields directly from each message while preserving
   optional attribute presence and original BMP header timestamps. Peer and router
   lifecycle events have no such
   schema. Use `BmpPeerEvent` and `BmpRouterEvent` protobuf messages and carry the
   typed event in the corresponding state input through to the Core projector.
   Acknowledge only after the normal row and state handoffs. Preserve the
   existing retry budget and charge the actual encoded bytes. Keep the wire
   payload immutable across retries. Reject JSON on all three subjects.
7. Receive crate. The trap daemon builds and uses its UDP part first; syslog and
   the flow collector follow. The flow collector adopts only this crate; it already publishes
   protobuf.

Which crates each collector adopts:

| Collector | receive | rules | publish |
| --- | --- | --- | --- |
| Syslog | yes | yes | yes |
| OTLP logs | no (gRPC and HTTP) | yes | yes |
| SNMP traps | yes | no | yes |
| BMP | no | no | yes |
| Flows | yes | no | no |

### 8. Traps need no rules

Trapd maps SNMP fields using its MIB catalog. It runs no rules engine.
`add-snmp-trap-engine-and-mib-library` defines the record and stream.

## Risks / Trade-offs

- **Reading the hub bucket through a leaf is not deployed anywhere today**
  (decision 3). Mitigation: task 2.1 re-verifies it before other edge work.
- **An edge collector restarted while its site is disconnected runs without
  rules** until the leaf reconnects (decision 3). Accepted.
- **Records before the first ruleset lose rule effects** (decision 4).
  Mitigation: the collector exposes its ruleset status, and the stored row
  shows whether rules ran.
- **Custom trap rule behavior changes.** Use alert and event promotion rules on
  the translated fields. The rule editor and seed catalog omit the trap subject.
- **Zero-copy backends need kernel features and privileges.** They stay
  optional and off by default, as `add-zero-copy-log-receivers` requires.
- **Three crates is more surface than one collector.** Mitigation: each crate
  is extracted from code that already runs in production, not designed ahead
  of a second user.

## Migration Plan

1. Core writes bundles to both the datasvc bucket and the rules bucket.
2. Collectors that read the rules bucket ship. Old collectors keep reading
   datasvc.
3. One release later, the collector's datasvc role is removed. Core stops
   writing bundles to datasvc once no consumer reads bundles from datasvc, and
   not before one release after the NATS reader ships. Per-rule keys and the
   index are a separate write and are unaffected.
4. Switch the syslog and trap publishers, broker grants and consumers
   together. The writer rejects untyped collector payloads immediately.
   Roll back these components together if needed.

## Open Questions

- Which hub account does a managed leaf bind to, and do its permissions let a
  leaf client read the rules bucket in the hub domain? (Task 2.1.)
- Who else reads the per-rule keys and index `ZenRuleSync` writes to datasvc?
