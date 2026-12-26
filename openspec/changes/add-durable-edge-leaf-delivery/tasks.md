## 1. Prerequisites
- [ ] 1.1 List every subject that crosses a leaf connection today, in both directions, from code and from a broker trace of a synthetic site with every collector type. Record it in design.md D4. RUM policy requests and `flow.host-slice.>` need an explicit answer.
- [ ] 1.2 Check whether the managed flow-collector grant lets it start: it requests `STREAM.INFO.events`, which the grant omits. Fix it if it fails, or `flows` never exists on a leaf.

## 2. Reading a leaf
- [ ] 2.1 Leaf registry in core: domain, streams, creation time, switch state and last contact for each managed leaf, stored in CNPG and changed through Ash actions.
- [ ] 2.2 `ConsumerReconciler`: create one durable per leaf stream, `sr_ew_<stream>_<domain>`, without a filter, using only `STREAM.INFO.<stream>`, `CONSUMER.CREATE` and `CONSUMER.INFO` on the leaf's domain; never look a leaf stream up by subject or create or update it. Retry with backoff per leaf; create durables again when missing.
- [ ] 2.3 Leaf reader: one supervised process per leaf stream and replica, outside the hub `Producer`, with its own pull budget, long-poll pulls into `sr.leafread.<domain>.` inboxes and a bounded number of held messages; hands each message to the existing batcher and processor for its subject. `ARANCINI_CAUSAL` only on the coordinator. Test that an unreachable leaf holds no budget and does not delay another leaf or a hub stream.
- [ ] 2.4 Acknowledge only reply subjects in either form of design.md D4 for the reader's own durable. Acknowledge, drop and count a subject that managed collectors do not store in that stream.
- [ ] 2.5 Row identity, and the `RetryLimit` and `FailureLog` key, from domain, stream creation time, stream and sequence. Test that two leaves with the same sequence, and one leaf with a replaced store, produce distinct rows and separate failure counts.
- [ ] 2.6 BMP projector: compare sequences only within one source. After a change of source, store a message older than the router's current state (by event time) as an event without changing router or peer state, and test it.

## 3. Grants
- [ ] 3.1 Replace the managed leaf's `>` grant with the list of design.md D4, generated from the site's collectors.
- [ ] 3.2 Add core's grants in the Helm chart.
- [ ] 3.3 Test a synthetic site with every collector type under the new grant, and fail on any permission violation in the hub's or the leaf's NATS log.
- [ ] 3.4 Test against a real broker that a leaf client cannot add to a hub stream, acknowledge a hub consumer, delete another leaf's stream or durable, or publish to another leaf's inboxes.

## 4. Switch
- [ ] 4.1 Switch each eligible leaf in the order of design.md D8, one at a time, resuming after a core restart at any step.
- [ ] 4.2 Test a switch under load: every message stored, and none crossing live after the leaf has reconnected.
- [ ] 4.3 Test that BMP events that crossed live before the switch create no second row when they are read again.

## 5. Bundles, limits and status
- [ ] 5.1 A site with a managed leaf does not offer the unmanaged leaf bundle, whose `setup.sh` would overwrite the managed configuration and return the leaf to the shared domain.
- [ ] 5.2 Generated collector configuration for an edge site sets a 7-day age for `events` and `flows`; sizes stay as in `jetstream-sizes.env`. flowgger and trapd create `events` with the same size and age as otel.
- [ ] 5.3 Status, waiting count and expired-unread count on the edge site page and its API; the two events.
- [ ] 5.4 Show the waiting count in the revoke confirmation.

## 6. Proof
Each test runs a real hub and leaf on the shipped NATS versions, waits for a signal and not for a time, and has an explicit failure branch.
- [ ] 6.1 Extend the hub and leaf harness of `//integration_tests/edge_record:nats_certificate_revocation_test`, including its local authorization and certificates, which the design tests did not cover.
- [ ] 6.2 Messages stored during a link cut arrive once, with a hub restart during the cut. Show that the test fails on the code before this change.
- [ ] 6.3 The leaf's process is killed under load; the leaf's store is replaced; the telemetry store is down while the leaf receives.
- [ ] 6.4 Messages that expire on the leaf during a cut are counted and raise the event; read messages that expire count as zero lost.
- [ ] 6.5 200 leaves with up to three readers each, most idle and some unreachable: record core's CPU, memory and pull rate, and show that hub streams and healthy leaves are not delayed.
- [ ] 6.6 On a non-production leaf, repeat the check that found the defect: one marked message before, during and after a link cut, each looked up in ServiceRadar.

## 7. Documentation and follow-up
- [ ] 7.1 Update `docs/local-leaf-certificate-policy.md`, which says no leaf-to-hub delivery is established, and the edge onboarding pages.
- [ ] 7.2 Point `add-snmp-trap-engine-and-mib-library` task 6.14 at task 3.1 when it is done, and close task 4.3 of `add-hosted-edge-leaf-connectivity` for managed leaves.
- [ ] 7.3 Add the gate cases of section 6 to `add-rust-telemetry-writer`.
- [ ] 7.4 File an issue for signals that cross a leaf without being stored there: MQTT camera events and Falco alerts.
