## 0. Decisions and prerequisites
- [x] 0.1 Record the owner's decisions of 2026-12-25 in design.md: the 2,000,000 records/s target, a standalone Rust writer, every dataset in one switch, taking over the EventWriter half of `scale-alert-evaluation-pipeline`, no write-path redaction, and carrying fixes that land before the switch.
- [ ] 0.2 Obtain the owner's answers to design.md Open Questions 1 to 5 and record them as resolved.
- [ ] 0.3 Archive `scale-event-writer-across-core-replicas` so that the requirements this change removes exist in `openspec/specs/event-writer-placement`.
- [x] 0.4 Amend the pending changes this one overlaps: point `scale-alert-evaluation-pipeline` tasks 2.2, 2.3, 2.5 to 2.8, 6.3, 6.4 and the dead-letter copy of 6.5 here; drop the redaction wording from the `accelerate-log-ingestion` log-ingestion delta, proposal and design; record that its task 4.1 comparison is decided.
- [ ] 0.5 Re-read the modules `streams.md` marks (re-check) and the ones its inventory read only in part (`BmpSessions.Projector`, the exposure helpers, the mapper, sweep, plugin, endpoint-inventory and bumblebee ingestors, `SyncIngestorQueue`), and correct the inventory before their family is moved.
- [ ] 0.6 Write the owner protocol for edge records, for exposure delivery, for analytics lifecycle and for Trivy promotion: the invariants each keeps today, how the writer and core's owner keep them, and one fault-injection case per invariant. Review each before its code is written.
- [ ] 0.7 Inventory every caller of the Elixir EventWriter modules and every writer of each table in `streams.md`, including raw Ecto and dynamic dispatch, before deleting or moving any of them.

## 1. Fix in the Elixir EventWriter now
These are correctness fixes or deletions. No other Broadway rework is done.
- [x] 1.1 #7823 (delivered by #7833): classify store overload and database availability errors as transient; give every durable whose records are stored an unlimited delivery count with a back-off list, applied to existing durables on upgrade; never end a delivery for a transient failure. Test with an outage longer than the whole back-off list. What the writer still adds (a message that is given up is first copied to the dead-letter stream) is task 4.4.
- [ ] 1.2 Make the `bgp_routing_info` upsert idempotent across redelivery, so a redelivered flow batch is not counted twice; take its row locks in a fixed order.
- [ ] 1.3 Replace the per-MAC OUI query in flow enrichment with an in-memory table loaded once and refreshed on change.
- [ ] 1.4 Delete write-path redaction from the `Logs` processor (#7824 step 1). Keep `SecretRedaction` for ServiceRadar's own logs and for the web UI's display path.
- [ ] 1.5 Record 1.1 to 1.4 in `carried-fixes.md` as they merge.

## 2. Oracle and gates first
- [ ] 2.1 Write invented fixtures for every stream in `streams.md`, covering every branch of its processor: reserved documentation addresses and names only, nothing exported from a deployment.
- [ ] 2.2 Commit the oracle: for each fixture, the rows per table, candidates, state inputs and publishes it must produce, with the list of deliberate differences and their reasons. A high-severity promotion with no matching stateful rule still produces exactly one promotion `Alert`; that case is held by the oracle and is not a deliberate difference. Add the Elixir test that holds today's processors to it.
- [ ] 2.3 Measure today's EventWriter on the same fixtures (records per core-second per dataset) and record it as the baseline the writer is compared with.
- [ ] 2.4 Add W1 (transform floor, Criterion) and W2 (parity) as Bazel tests on RBE; give each an explicit failure branch.
- [ ] 2.5 Add W3 (faults) with a real `nats-server`, a fake Stream Load endpoint that can refuse, overload, drop a response and reject rows, and the fixture CNPG: every case in design.md D13 and every gate case in `carried-fixes.md`.
- [ ] 2.6 Add W5 (footprint) per pull request.
- [ ] 2.7 Extend the synthetic fleet generator of `scale-alert-evaluation-pipeline` task 1.2 to every stream, with per-record ids and a store-side count by id; add W4 (replica set) and W6 (fleet scale) as in-cluster disposable-namespace runs.
- [ ] 2.8 Decide with the owner where W6 runs at full rate (design.md Open Question 3) and write the reference topology down.

## 3. Shared crates
Source and test files stay near 500 lines each, with tests in their own files.
- [ ] 3.1 Define the protobufs: `serviceradar.writer.v1.StateInput` and its per-family payloads, the flush notification, and writer settings. Take over `serviceradar.alerts.v1.Candidate` (`scale-alert-evaluation-pipeline` task 2.6). The writer uses the frozen `v1` hash over 1,024 virtual partitions and the 128-block layout that `scale-alert-evaluation-pipeline` task 2.6 defines, unchanged; the control message protobufs stay there.
- [ ] 3.2 `rust/jetstream-pull`: a pull consumer on `async-nats` that binds only, long-polls with expiry and heartbeats, sizes pulls by bytes and count, settles every pull, sends in-progress and negative acknowledgements, and batches acknowledgements.
- [ ] 3.3 `rust/starrocks-load`: a Stream Load client with kept-alive connections, a streamed body, a label from the body digest, redirect handling that sends the body once, load-state resolution, and a classification of overload, transient and data errors.
- [ ] 3.4 Measure JSON against CSV bodies, body compression, merge commit, resource-group placement of loads and conditional partial updates on the pinned StarRocks release, with the parity fixtures; select by measurement and record it.
- [ ] 3.5 `rust/cnpg-copy`: binary `COPY` to a staging table and one insert that ignores existing rows, in one transaction, through PgBouncer.
- [ ] 3.6 `rust/rule-index`: compile and match stateful and promotion rules, proven on the golden traces; expose it to core through a NIF for rule preview (takes over `scale-alert-evaluation-pipeline` tasks 2.2 and 2.3).
- [ ] 3.7 `rust/zen-normalize`: rule guards, identity-rule recognition, and native implementations of bundled field mappings used only while digests match, each property-tested against the engine; record Criterion before and after.
- [ ] 3.8 Snapshot client: manifest, digest check, build off the record path, atomic swap, last valid version kept, version and age reported.

## 4. The service
- [ ] 4.1 `rust/telemetry-writer`: one worker per core, each with its own runtime, connection, subscriptions, buffers and store connections; readiness; the termination sequence of design.md D11.
- [ ] 4.2 Per-table coalescer and acknowledgement tracking across tables, candidates and state inputs (takes over `scale-alert-evaluation-pipeline` task 6.4).
- [ ] 4.3 Per-dataset adaptive load admission within CNPG bounds.
- [ ] 4.4 Failure handling: split a rejected load by source message, dead-letter copy before a delivery ends, independent units acknowledged independently (takes over the dead-letter copy of `scale-alert-evaluation-pipeline` task 6.5).
- [ ] 4.5 Candidate publisher: group key, violation increment, recovery flag and seasonal disposition; the evaluation projection; a candidate above `candidate_inline_max_bytes` published with the stored-record reference and the rule-read fields that fit, only after its record is stored (the owner's completion from the stored record stays in `scale-alert-evaluation-pipeline` task 2.5); pipelined across keys and serial within a key; block-leased consumption of alert-feeding streams (takes over `scale-alert-evaluation-pipeline` tasks 2.5, 2.7 and 2.8).
- [ ] 4.6 State-input publisher with per-worker seen-sets for the service catalog and interface cache; flush notifications.
- [ ] 4.7 `TelemetryWriterSettings` in CNPG with code defaults, published by core and applied without restart (takes over `scale-alert-evaluation-pipeline` task 6.3).
- [ ] 4.8 Health and metrics published through JetStream with bounded labels.
- [ ] 4.9 Bazel targets, the container image and its signing, as for the other Rust services.

## 5. Transforms, one family at a time
Each family merges only when it passes W1 and W2.
- [ ] 5.1 Logs: OTLP, normalized OTLP batches, JSON through Zen, stable ids, attribution, promotion, and the promotion-alert state input for a promotion rule whose alert setting is on (design D6); and `SNMP_TRAPS` (`streams.md`, per `add-snmp-trap-engine-and-mib-library`).
- [ ] 5.2 Metrics: `MetricBatch`, series keys.
- [ ] 5.3 OpenTelemetry metrics (attribute hash v2, both tables) and traces (trace write gate, refresh request).
- [ ] 5.4 Flows, flow attribution observations and versioned attribution updates.
- [ ] 5.5 Events, PowerDNS, AXIS MQTT events, Falco, and the Horizon projection.
- [ ] 5.6 RUM beacons, availability transitions, MTR and ad hoc scan results. Generic `telemetry.*` is retired and unprovisioned. Task 5.2 covers its replacement, `metrics.>`.
- [ ] 5.7 Exposure transitions, dimensions and snapshots, per the protocol of 0.6.
- [ ] 5.8 Trivy, Kubernetes inventory, BMP, Arancini, SIEM and analytics signals.
  - [x] Publish typed Kubernetes snapshots and OTLP field lists for Trivy on JetStream.
  - [x] Validate binary inputs in Rust and reuse their bytes in the state handoff.
  - [x] Verify publisher, writer and owner parity, empty snapshots and malformed frames.
- [ ] 5.9 Edge records: envelope checks, bulk contracts stored in one pass, ledger inputs, dead letter, per the protocol of 0.6.
- [ ] 5.10 Quarantine and unmatched subjects.

## 6. Core
- [ ] 6.1 Publish the snapshots of design.md D8 through the transactional outbox on change, each with a manifest and digest.
- [ ] 6.2 Add `STATE_V1` and its durables to the consumer reconciler, with a CNPG size setting and a code default from the active JetStream profile.
- [ ] 6.3 Build the state owners, one per family in `streams.md`, each idempotent by key and held to the oracle, including the promotion-alert owner that creates the `Alert` through `AlertGenerator` by fire key (`scale-alert-evaluation-pipeline` task 4.8); leased block ownership for the families that need one writer.
- [ ] 6.4 Batch the edge owner's slot and ledger commits.
- [ ] 6.5 Relay flush notifications to the existing PubSub topics.
- [ ] 6.6 Consume trace-summary refresh requests into the existing job, keeping its SQL and its one-hour catch-up bound.
- [ ] 6.7 Add a StarRocks resource group for the writer's sessions, and a per-dataset bucket count setting applied to future partitions.
- [ ] 6.8 Report every writer replica in cluster health.
- [ ] 6.9 Add the writer's CNPG role, limited to telemetry tables.

## 7. Read-time redaction policy
- [ ] 7.1 Add the CNPG setting, disabled by default, with the built-in patterns and operator-named attribute keys.
- [ ] 7.2 Apply it in SRQL to returned text and attribute values, and test it through the JSON API and MCP.
- [ ] 7.3 Document what is and is not protected: stored data, backups, notifications and exports.

## 8. Deployment
- [ ] 8.1 Helm: the Deployment, a disruption budget, topology spread, optional autoscaling on consumer lag, network policy, the NATS identity and its permissions; remove `EVENT_WRITER_WORKERS`. Add chart tests.
- [ ] 8.2 Docker Compose: add the service.
- [ ] 8.3 `serviceradar-control`: render the service for hosted installs.

## 9. Switch and removal
- [ ] 9.1 Rehearse the switch on a disposable namespace from a populated backlog, with a rolling deploy, together with the `scale-alert-evaluation-pipeline` cutover; verify the stored set by synthetic id.
- [ ] 9.2 Reconcile `carried-fixes.md` against the commit history of its watched paths since the baseline; every commit is either held by the oracle or listed.
- [ ] 9.3 In the switch release, delete the Elixir EventWriter pipelines, producer and processors, the write paths only they used, and the Elixir rule matcher; confirm with a workspace search that no caller remains.
- [ ] 9.4 Update the JetStream rule in `AGENTS.md` to name the writer, `docs/docs/architecture.md`, `docs/docs/data-pipeline.md`, the capacity page and the runbooks.
- [ ] 9.5 Replace every budget in design.md D15 with the measured figure.
- [ ] 9.6 Label any live scenario that was not driven.
