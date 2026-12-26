## 1. Prerequisites
- [ ] 1.1 List every subject that crosses a leaf connection today, in both directions, from code and from a broker trace of a synthetic site with every collector type. Record it in design.md D4. RUM policy requests and `flow.host-slice.>` need an explicit answer.
- [ ] 1.2 Check whether the managed flow-collector grant lets it start: it requests `STREAM.INFO.events`, which the grant omits. Fix it if it fails, or `flows` never exists on a leaf.

## 2. Reading a leaf
- [ ] 2.1 Leaf registry in core: domain, streams, creation time, switch state and last contact for each managed leaf, stored in CNPG and changed through Ash actions.
- [ ] 2.2 Leaf reader: one supervised process per leaf stream in the deployment, on the coordinator under `CoordinatorSupervisor`, outside the hub `Producer` and not a Broadway pipeline. It starts, and starts again after a missing-durable or missing-stream error, in the order of design.md D2: create its durable `sr_ew_<stream>_<domain>` without a filter, read `STREAM.INFO.<stream>`, store a new creation time and starting `last`, then pull. It uses only `STREAM.INFO`, `CONSUMER.CREATE`, `CONSUMER.INFO` and `CONSUMER.MSG.NEXT` on the leaf's domain with reply inboxes under `sr.leafread.<domain>.`, never looks a leaf stream up by subject and never creates or updates it, and retries with backoff per leaf. It has its own pull budget, long-poll pulls into `sr.leafread.<domain>.` inboxes and a bounded number of held messages; groups messages by subject with the existing routing and runs the existing processor modules through `BatchRun` and `RetryLimit`. Test that an unreachable leaf holds no budget and does not delay another leaf or a hub stream, and that a new coordinator continues from the leaf's durable.
- [ ] 2.3 Refuse a message whose reply subject is not in either form of design.md D4 for the reader's own durable: not stored, nothing published to its reply subject, counted. Acknowledge, drop and count a subject that managed collectors do not store in that stream.
- [ ] 2.4 Row identity, and the `RetryLimit` and `FailureLog` key, from domain, stream creation time, stream and sequence. Test that two leaves with the same sequence, and one leaf with a replaced store, produce distinct rows and separate failure counts.
- [ ] 2.5 BMP projector: scope `last_stream_seq` by source in both `bmp_router_connections` and `bmp_peer_sessions`, and store the last event time on router connections. After a change of source, a message older than the router's current state (by event time) does not change router or peer state. Test both, including a newer peer transition after a switch.

## 3. Grants
- [ ] 3.1 Replace the managed leaf's `>` grant with the list of design.md D4, generated from the site's collectors.
- [ ] 3.2 Add core's grants in the Helm chart.
- [ ] 3.3 Test a synthetic site with every collector type under the new grant, and fail on any permission violation in the hub's or the leaf's NATS log.
- [ ] 3.4 Test against a real broker that a leaf client cannot add to a hub stream, acknowledge a hub consumer, delete another leaf's stream or durable, or publish to another leaf's inboxes.

## 4. Switch
- [ ] 4.1 Switch each eligible leaf in the order of design.md D8, one at a time, resuming after a core restart at any step. Test a switch that failed before step 3 and is retried after messages expired: they count zero lost.
- [ ] 4.2 Test a switch under load: every message stored, and none crossing live after the leaf has reconnected.
- [ ] 4.3 Test that BMP events that crossed live before the switch create no second row when they are read again.

## 5. Bundles, limits and status
- [ ] 5.1 Generated collector configuration for an edge site sets, for every collector, the packaged sizes (2 GiB `events`, 3 GiB `flows`, 2 GiB `ARANCINI_CAUSAL`) and a 7-day age for `events` and `flows`; `jetstream-sizes.env`, where installed, overrides the size with the same values. flowgger and trapd set and reconcile a size or age limit on `events` only when it is configured for them, and otherwise leave the stream's limits alone; `serviceradar-trapd.service` loads `jetstream-sizes.env`. The CLI's `mergeManagedConfiguration` treats the stream size and age as owned by the generated configuration for flow-collector, trapd and flowgger; test that an installed 2-hour age becomes 7 days when the configuration is installed again.
- [ ] 5.2 Status, waiting count and expired-unread count on the edge site page and its API, beside the site's connection status; the registry fields and counting rule of design.md D10, with the status check performed by the stream's reader, which stores `last` and the total in one update; status checks with reply inboxes under `sr.leafread.<domain>.`; the two events.
- [ ] 5.3 Show the waiting count in the revoke confirmation.

## 6. Proof
Each test runs a real hub and leaf on the shipped NATS versions, waits for a signal and not for a time, and has an explicit failure branch.
- [ ] 6.1 Extend the hub and leaf harness of `//integration_tests/edge_record:nats_certificate_revocation_test`, including its local authorization and certificates, which the design tests did not cover.
- [ ] 6.2 Messages stored during a link cut arrive once, with a hub restart during the cut. Show that the test fails on the code before this change.
- [ ] 6.3 The leaf's process is killed under load; the leaf's store is replaced, and its new messages get new row identities and are not dropped as duplicates or as old BMP state; the telemetry store is down while the leaf receives.
- [ ] 6.4 Messages that expire on the leaf during a cut are counted once and raise the event, when a new message is read before any status check, when nothing new arrives, and when a status check runs while the message after the gap is delivered but not yet processed. Read messages that expire, also when new messages follow, messages that aged out before the switch, the first message of a leaf switched while its stream was empty, and delivered messages dropped on the way count as zero lost.
- [ ] 6.5 200 leaves with up to three readers each on one coordinator, most idle and some unreachable: record the coordinator's CPU, memory, pull rate and the highest message rate it sustains, and show that hub streams and healthy leaves are not delayed.
- [ ] 6.6 On a non-production leaf, repeat the check that found the defect: one marked message before, during and after a link cut, each looked up in ServiceRadar.

## 7. Documentation and follow-up
- [ ] 7.1 Update `docs/local-leaf-certificate-policy.md`, which says no leaf-to-hub delivery is established, and the edge onboarding pages.
- [ ] 7.2 Point `add-snmp-trap-engine-and-mib-library` task 6.14 at task 3.1 when it is done, and close task 4.3 of `add-hosted-edge-leaf-connectivity` for managed leaves.
- [ ] 7.3 Add the gate cases of section 6 to `add-rust-telemetry-writer`.
- [ ] 7.4 File an issue for signals that cross a leaf without being stored there: MQTT camera events and Falco alerts.
