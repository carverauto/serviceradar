# Change: Run rules and binary encoding in the collectors, on shared crates

## Why

Syslog and traps share the need for efficient delivery over JetStream. A
collector can map a record when it receives it and send a binary batch to
the Rust telemetry writer. A ruleset change closes the batch. A missing
ruleset must never change the wire format.

The collectors maintain separate socket loops and publish code. Shared
libraries can centralize batching, rule distribution and broker limits
without coupling their protocol decoders.

## What Changes

- **Rule bundles move to their own NATS key-value bucket.** Core writes
  bundles there. A collector reads and watches the bucket over the NATS
  connection it already has. One release after the NATS reader ships, the
  collector's datasvc client, its datasvc role and its `[rules.datasvc]`
  configuration are removed. **BREAKING** for hand-maintained collector
  configuration.
- **Edge collectors read the hub's rules bucket through their leaf.** The
  leaf connection already reaches the hub's JetStream; the collector addresses
  the hub's JetStream domain over its local leaf. Nothing is replicated and
  nothing new is exposed to the edge. A running collector keeps its active
  ruleset while the site is disconnected.
- **A collector without a ruleset passes records through.** It publishes them
  in the binary batch format with the built-in field mapping and no rules, as
  an ordinary syslog collector would, on the same `logs.normalized.<kind>`
  subject and without the `Sr-Ruleset-Id` header. EventWriter stores such a
  batch without rules; the NATS publish permission on that subject, held only
  by collector identities and the edge leaf that forwards an edge collector's
  batches, is what authorizes it. It no longer publishes JSON
  for core to normalize.
- **The Rust telemetry writer consumes binary batches.** The collector
  applies syslog rules. The trap engine produces finished records without
  Zen. **BREAKING** The writer rejects `logs.syslog` and `logs.snmp` payloads.
  Internal application logs keep their own rules.
- **Shared Rust crates** hold what every collector needs: receive (portable
  batched sockets, with io_uring and AF_XDP backends where verified), rules
  (fetch, watch, verify, compile, apply) and publish (binary batches into NATS
  with stable retry). Each collector adopts the crates it needs and keeps its
  protocol parser and its record-to-column mapping: syslog uses all three,
  OTLP logs use rules and publish, the trap daemon uses receive and publish,
  the BMP collector uses publish, and the flow collector, which already
  publishes protobuf, uses receive.
- **Collectors move onto those crates one at a time**, in this order: syslog
  (already most of the way), OTLP logs, the SNMP trap daemon, the BMP
  collector, then the flow collector's receive path.
- **The trap daemon emits final fields itself and runs no rules.** It uses the
  receive and publish crates. Its record, subject, stream and tasks are defined by
  `add-snmp-trap-engine-and-mib-library`.

This change builds on `accelerate-log-ingestion` (rules at the collector,
binary batches) and `add-zero-copy-log-receivers` (receive backends) and
widens their scope from the log collector to every collector. It amends the
"Versioned ruleset activation" requirement in `accelerate-log-ingestion`,
which named datasvc as the transport.

## Impact

- Affected specs: `collector-rule-distribution` (new),
  `collector-ingest-pipeline` (new), `observability-rule-management`,
  `zen-rule-editor`; pending change `accelerate-log-ingestion`
  (`log-ingestion`).
- Affected code: `rust/zen-normalize`, `rust/flowgger`, `rust/log-collector`,
  `rust/otel`, `rust/trapd`, `rust/bmp-collector`, `rust/flow-collector`, new
  crates under `rust/`; `ServiceRadar.Observability.ZenRuleSync` and
  `Zen.RuleBundle`; `EventWriter.Processors.Logs`; edge permission and collector
  bundle generators; NATS users and permissions in the chart and Compose; the
  chart hub's JetStream domain.
- Not affected: Falco ingestion (an external falcosidekick publishes it), the
  agent-relayed OTLP path, and core's internal logs.
