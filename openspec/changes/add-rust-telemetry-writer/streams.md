# Stream inventory and split of work

Read from `staging` on 2026-12-25 (`pipeline.ex` `batcher_rules/0` and
`get_processor/1`, `config.ex`, and each processor's `process_batch/1`
followed one or two calls out). Entries marked (re-check) were read only in
part; task 0.5 re-reads them before their family is moved.

"Either store" means the one active telemetry backend: StarRocks when it is
enabled, CNPG when it is not. Never both.

## How each stream is split

The **writer** column is what `serviceradar-telemetry-writer` does itself. The
**core owner** column is state in CNPG or Dgraph that core keeps applying,
from the state inputs the writer publishes (design D2). "Candidates" are the
alert candidates of `scale-alert-evaluation-pipeline`.

Edge add-on verdicts on `signals.analytics.predictions.edge.>` carry OTLP
KeyValueList protobuf. The prediction owner receives the same series key
and event identity as the producer's attested record. The correlation
subscriber reads those fields directly on both the ordinary and block-routed
edge subjects. An update refreshes the same finding and a clear removes it.
Only collector payloads allow 32 levels of nesting. Ordinary OTLP metric
attribute identities keep their existing 16-level canonical cutoff.

| Stream or subject | Today's processor | Writer | Core owner |
|---|---|---|---|
| `logs.>` | `Logs` | decode (OTLP, normalized OTLP batches, OTLP exports on `logs.otel.addon` and `logs.otel.plugin`, JSON through Zen), stable ids, attribution, rows to `logs`; promotion match, promoted rows to `events`; candidates | service catalog; promotion `Alert` from the promotion-alert state input, idempotent by fire key (design D6) |
| `metrics.>` | `Metrics` | decode `MetricBatch`, series keys, rows to `timeseries_metrics`; candidates | `device_snmp_facts`, `Interface` host observations |
| `otel.metrics.>` | `OtelMetrics` | decode, attribute hash v2, rows to `otel_metric_points` and `otel_metrics` (both or neither) | service catalog |
| `otel.traces.>` | `OtelTraces` | decode, rows to `otel_traces`, honours the trace write gate | service catalog; trace summary refresh request |
| `flows.raw.*` and configured extras | `Flows` | decode, enrichment from snapshots, rows to `ocsf_network_activity` (StarRocks only; acknowledged unstored without it, as today) | `netflow_interface_cache`, `bgp_routing_info` (made idempotent, task 1.2) |
| `flows.attribution.observations` | `FlowAttributionObservations` | rows to `flow_process_attribution_observations` (StarRocks only) | none |
| `events.flow.attribution` | `FlowAttributionUpdates` | versioned partial update of `ocsf_network_activity` (StarRocks only; acknowledged unstored and counted without it) | none |
| `events.>` | `Events` | decode OCSF (OTLP KeyValueList protobuf on `events.ocsf.collector.v1`), rows to `events`; Horizon projection rows and publishes; candidates | none beyond the candidate path |
| `pdns.ocsf` | `PowerDNS` | OTLP KeyValueList protobuf, DNS Activity class 4003 only, rows to `events` and candidates | none |
| `mqtt.events.>` | `AxisMqttEvents` | decode AXIS JSON, attribution, rows to `events`; candidates | none |
| `falco.logs` | `FalcoEvents` | decomposition, rows to `logs` and `events`; candidates | service catalog |
| `rum.beacons.>` | `RumBeacons` | rows to `rum_beacons` | none |
| `availability.transitions.>` | `AvailabilityTransitions` | rows to `device_availability_transitions` | none |
| `mtr.results.>` | `Mtr` | rows to `mtr_traces` and `mtr_hops` | Dgraph `MTR_PATH` edges |
| `scans.results.>` | `AdhocScan` | decode and validate | `adhoc_scan_results` (CNPG in both modes) |
| `vulnerability.assessment.transitions.>` | `ExposureTransitions` | rows to `exposure_facts`, `exposure_transitions_log`, `exposure_retired_ordinals` (StarRocks only; not consumed without it) | delivery journal `exposure_delivery_batches`, bucket ownership (design D2, protocol task 0.6) |
| `exposure.dimensions.*` | `ExposureDimensions` | rows to `exposure_cve_dim`, `exposure_package_dim` (StarRocks only; not consumed without it) | delivery lanes 16 and 17, per the delivery protocol (task 0.6) |
| `exposure.>` (recovery) | `ExposureSnapshots` | rows for snapshot pages (StarRocks only; not consumed without it) | `exposure_snapshot_generations`, `exposure_delivery_batches`, finalizer fence, bucket delivery lanes, per the delivery protocol (task 0.6) |
| `trivy.report.>` | `TrivyReports` | OTLP KeyValueList, rows to `logs`; state input | service catalog; `trivy_reports`, `trivy_findings`, `last_promoted_digest`; decides each finding transition and publishes its event on an `events.` subject; creates the priority `Alert` for a Critical transition, as `AlertGenerator` does today; records the new digest only after that publish has a PubAck and, for a Critical transition, the alert exists (protocol task 0.6) |
| `inventory.k8s.nodes` | `K8sNodes` | node snapshot protobuf | `k8s_node_snapshots`, `k8s_nodes_current`, readiness events |
| `inventory.k8s.public_endpoints` | `K8sPublicEndpoints` | public endpoint snapshot protobuf | `public_endpoints_current`, `k8s_public_endpoint_snapshots` |
| `arancini.updates.>`, `arancini.peers.>` | `AnalyticsSignals` | [Cap'n Proto updates and protobuf peer transitions](../../../rust/bmp-collector/README.md), rows to `bmp_routing_events` and `events`, candidates | typed `bmp_peer_sessions` inputs |
| `siem.events.>` | `AnalyticsSignals` | decode SIEM JSON, rows to `events`, candidates | causal transition decisions |
| `signals.analytics.predictions.>` | `AnalyticsSignals` | decode, rows to `events` after the owner commits | `anomaly_episodes`, `anomaly_transitions`, lifecycle `ocsf_events` rows (protocol task 0.6) |
| `signals.analytics.inventory.>` | `AnalyticsSignals` | decode, rows to `events` after the owner commits | lifecycle `ocsf_events` rows, finding version fence |
| `arancini.routers.>` | `BmpRouterState` | decode and validate protobuf | `bmp_router_connections`, `bmp_peer_sessions` |
| `telemetry.edge-record.v1.bulk.>`, `-audit.`, `-recovery.v1` | `EdgeRecord` | envelope checks, contract decode, bulk contracts stored in the same pass (design D12) | slots, ledger, recovery control, 12 state-bearing projectors |
| `telemetry.edge-record-security-quarantine.*` | `EdgeRecordQuarantine` | log and count | none |
| `telemetry.edge-record-dlq.*` | `EdgeRecordDeadLetter` | none (depth reporting only) | none |
| unmatched (`events.syslog*`, `events.snmp*`, `snmp.traps*`) | `Default` | acknowledge and count, as today | none |

Generic `telemetry.*` is retired. EventWriter never provisioned a stream or
durable for it. Producers send `MetricBatch` on `metrics.>` and OpenTelemetry
metrics on `otel.metrics.>`. The `telemetry.edge-record` subjects retain their
separate bindings and bulk contracts.

## Streams defined by pending changes

Each row is defined by a pending OpenSpec change on `staging` that has not
yet shipped; the named change is the authority for its stream.

| Stream | Defined by | Subjects | Payload | Stream limits | Writer | Core owner |
|---|---|---|---|---|---|---|
| `SNMP_TRAPS` | `add-snmp-trap-engine-and-mib-library` | `traps.snmp.v1.<partition>.b<block>`, where `<partition>` is one safe subject token encoding the partition name reversibly and `<block>` is hashed from the source address with the `scale-alert-evaluation-pipeline` layout; NATS permissions restrict each trap receiver and edge leaf to its own partition and deny `traps.snmp.v1.>` to wildcard identities. The writer takes the partition from the delivered subject, never from a header or the record, and ignores `Sr-Agent-Id` and `Sr-Partition` on this subject (no agent is claimed; the record may name the collector only as descriptive text) | zstd-compressed OTLP log batches (closed at 256 records, 256 KiB or 100 ms; writer limits the decompressed size) with the `otlp-normalized-v1` schema header, already translated by `trapd`: no Zen, no JSON; batches without a known schema header are refused and counted | Core creates and reconciles `SNMP_TRAPS` and its per-block consumers; the writer only binds. Finite size in every JetStream profile (`compact` included); refuses new messages when full (`DiscardNew`); no age limit; frees space when stored; consumers have no delivery limit and back off | consumed per block by block lease (design D4), with per-block consumer filters across partitions, keeping order per source address; bulk loads combining many batches into `logs` (either store: StarRocks or CNPG) bounded by rows, bytes and age (up to 45,000 rows, 96 MiB or 2 s on StarRocks) with its own share of concurrent loads and waiting memory, acknowledging only after rows are stored; row ids derived from the message's `Nats-Msg-Id` header and the record's position in the batch, never from arrival, so the writer reads `Nats-Msg-Id` and a late or repeated batch is stored once under its own timestamps; `attributes.device_uid` resolved from source address and subject partition against confirmed device addresses only through core's device attribution snapshot (design D8; omitted without a unique match; failed lookup never fails the batch); promoted events carry `device_uid` and route through the rule index; design peak: 5,000,000 traps/min (about 83,334/s) for 30 min (150 million traps) stored within 4 h of peak end, and 250,000/s 60 s burst queued by `trapd` | none for raw trap rows (promotion rules follow the `logs.>` promotion-alert state input, design D6) |

`add-snmp-trap-engine-and-mib-library` is on `staging` and builds
no Elixir trap batcher: until this writer ships, EventWriter stores
`SNMP_TRAPS` through its existing `Logs` path, and bulk loading with its own
load share is built once, in this writer. "Partition" here is the network
partition for overlapping address space, not a tenant.

## Edge-record contracts

Bulk contracts carry telemetry that is republished today and decoded a second
time by a dataset processor. The writer stores them in one pass.

| Contract | Today | After |
|---|---|---|
| `metrics.batch` | republish to `metrics.*` | writer stores |
| `telemetry.batch` | republish metrics, topology, OCSF, logs, anomaly verdicts; discovery to the sync queue | writer stores the telemetry parts; discovery and topology are state inputs |
| `otlp.relay` | republish to OTel subjects | writer stores |
| `netprobe.flow_attribution` | republish to `flows.attribution.observations` | writer stores |
| `addon.record` | republish to `addons.records.<addon>.v1` | unchanged republish (the consumer is not EventWriter) |
| `mtr.scheduled_trace` | rows, Dgraph, service state | writer stores rows; core owner applies the rest |

State-bearing contracts stay in core, each as a state input carrying the
decoded record: `edge.recovery_control`, `sweep.observation`,
`sweep.unleased_results`, `plugin_results.batch` (re-check),
`mapper.devices.batch`, `mapper.interfaces.batch`, `mapper.topology.batch`,
`netprobe.discovery.batch`, `sync.page.batch`, `workload_identity.snapshot`,
`k8s.public_endpoints.snapshot`, `endpoint_inventory.scan` (re-check),
`bumblebee.scan` (re-check).

## What EventWriter publishes today

These publishes move with the code that makes them. A publish that only fed
another EventWriter processor disappears (the writer handles the record in
one pass); the rest keep their subjects.

| Subject | Publisher today | After |
|---|---|---|
| `metrics.*` from edge records and sweep host gauges | `MetricsBatchProjection`, `TelemetryBatch`, sweep host metrics | edge records: gone (stored directly). Sweep host gauges: core owner keeps publishing |
| `otel.traces.raw`, `logs.otel`, `otel.metrics.*` | `OtlpRelay` | gone (stored directly) |
| `flows.attribution.observations` | flow attribution projector | gone (stored directly) |
| `serviceradar.horizon.outages.*`, `serviceradar.horizon.bgp.*` | `HorizonProjection` | writer |
| `serviceradar.horizon.topology.snapshot` | `TelemetryBatch` | core owner |
| `logs.internal.*`, `live.logs.internal.*` | `InternalLogPublisher` | core (not an EventWriter concern) |
| `telemetry.edge-record-dlq.*` | edge dead letter | writer |
| `exposure.delivery.recovery.*` | exposure delivery | per protocol task 0.6 |
| `addons.records.<addon>.v1` | `AddonRecord` | writer |
| `metrics.event_writer.warehouse`, `metrics.ingestion_lanes` | load health, runtime metrics | writer |
| `events.flow.attribution` | flow attribution correlator | core (the correlator is not moved) |

## Other consumers, unchanged

`horizon_topology_consumer.ex`, `edge/addon_returns.ex` and web-ng's
notification firehose consumers read their own streams and are not part of
this change. LiveViews depend on PubSub broadcasts, not on JetStream; design
D2 replaces those broadcasts with a notification subject.

## Processors that need one writer today

`TrivyReports`, `K8sPublicEndpoints`, `BmpRouterState` and `AnalyticsSignals`
for the Arancini, SIEM and prediction subjects run on the coordinator
only. Their state moves to core owners that take the fenced block leases of
`scale-alert-evaluation-pipeline` (its task 6.7), fed by state inputs whose
subjects carry the block.
