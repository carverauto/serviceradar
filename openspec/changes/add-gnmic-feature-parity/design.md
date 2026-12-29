## Context and scope

Use the upstream [v0.50.0 release](https://github.com/openconfig/gnmic/tree/674204e7af005fccce0211334adbab161d114e6d)
and the [reviewed main snapshot](https://github.com/openconfig/gnmic/tree/31d3bbda00adf6b54c5336f2c836484addb798ed).
Track the union, recording version-specific defaults and differences. Run
both reference versions where behavior differs. Freeze a baseline per report
and review drift before release. No upstream runtime dependency.

## Decisions

1. Share one Rust protocol core across the CLI, collector and library.
   Inject clocks, limits and effects. Borrow protobuf slices within the
   owning worker and keep one owner per target and stream generation.
   Keep YANG, formatting and export work outside the hot counter path.
   Retain portable TCP with verified TLS and AWS-LC for managed collection.
   Reuse the shared HTTP/JSON API, scope checks and redaction in managed mode.
2. Preserve flag names, precedence, file schemas, defaults, formats and
   exit behavior. Emit actionable configuration diagnostics with field
   paths and document migration guidance. Map credential inputs to
   encrypted inventory and scoped grants. Never import secrets into
   profiles, environment variables or manifests. If an upstream workflow
   cannot meet policy, reject it explicitly and keep the parity item open.
   No compatibility claim based on silently skipped flags, a plugin
   placeholder or a wrapper around the upstream CLI.
3. Keep device writes separate. A Set, GetSet or action that can write needs
   its own permission, target scope and credential purpose. Show the resolved
   targets and proposed changes before a bulk operation. Return per-device
   outcomes, including unknown outcomes after a timeout. No automatic replay
   of uncertain writes. Allow non-TLS and verification bypass only in an
   explicit standalone lab mode with synthetic targets and no managed grants.
4. Support arbitrary typed paths and extensions through a lossless binary
   stream distinct from the curated interface view. Define the schema,
   versioning, retention budget, routing, replay and writer contracts before
   enabling it. Keep exact counters, path keys, deletes, atomic boundaries,
   coalescing and timestamps. Avoid indexing arbitrary keys as metric labels.
   Use the existing MetricBatch, writer and timeseries_metrics for recognized
   counters and gauges. Query by device, source and exact interface with
   SRQL. Do not double count SNMP. No graph lookup on any required path.
5. Isolate outputs with independent quotas, explicit delivery policies and
   visible lag. In managed mode, adapters consume after JetStream. External
   sinks never bypass EventWriter or select a second internal store.
   StarRocks remains the sole telemetry store when enabled, otherwise CNPG.
   Protect actions, scripts and plugins with explicit policy and bounded
   execution. Preserve transformation order and isolate failure by pipeline.
6. Provision bounded local file storage and per-site permissions for
   enabled edge collectors. A leaf dials the hub, and direct raw metrics
   exports are denied. Reuse existing `LeafSources` reconciliation only if
   independently proven on real brokers to recover without silent loss or
   duplicates after copied messages leave the hub stream (empty hub source
   history), continued local publication during disconnection, hub restart
   and reconnection; otherwise require an explicit durable per-leaf reader
   with a persisted leaf cursor and commit-before-ack following
   [add-durable-edge-leaf-delivery](../add-durable-edge-leaf-delivery/design.md),
   or an equally proven mechanism. Never run competing edge-to-hub delivery
   paths for the same leaf stream. Check the domain, stream and sequence on
   PubAck, scope message identity by independent leaf domain and stream
   instance, and verify idempotent persistence by deterministically
   interrupting delivery after successful writer commit and before
   acknowledgement, proving redelivery and confirming via independent store
   readback exactly one row per expected source identity in each active
   telemetry store mode (StarRocks and CNPG) tested independently.
   Display local durability separately from hub ingest, writer commit and
   query freshness. Size backlog in bytes using measured bytes per message
   times message rate times outage duration with headroom. Catch-up
   requires forwarding faster than new arrivals. Report oldest age, drops,
   duplicates, gaps, stream limits and recovery time. Keep the hub-only
   default.
7. Prioritize protocol correctness, then pipeline compatibility, then
   deployment scale. Run the [comparison protocol](benchmarks.md) at every
   stage. A red benchmark blocks the parity milestone. It never justifies
   weaker durability, missing features or a broker change. Profile batching,
   outstanding acknowledgements and writer backpressure independently.
   A broker or warehouse replacement requires separate evidence and approval.

## Rollout and rollback

Ship independent opt-ins with compatibility reports. Shadow only synthetic
targets or a separately authorized read-only workload. Cut over one owner
per target after verifying readback. To roll back, stop assignments, drain
bounded work, fence the old generation, revoke grants and reinstate the
previous owner. Keep retained events and mutation audit history. Never
attempt to undo device changes by replaying a captured command.
