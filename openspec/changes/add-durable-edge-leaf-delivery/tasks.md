## 1. Prerequisites
- [ ] 1.1 List every subject that crosses a leaf connection today, in both directions, from code and from a broker trace of a synthetic site with every collector type. Record it in design.md D4. RUM policy requests and `flow.host-slice.>` need an explicit answer.
- [ ] 1.2 Check whether the managed flow-collector grant lets it start: it requests `STREAM.INFO.events`, which the grant omits. Fix it if it fails, or `flows` never exists on a leaf.

## 2. Reading a leaf
- [ ] 2.1 Leaf registry in core: domain, streams, creation time, switch state and last contact for each managed leaf, stored in CNPG and changed through Ash actions.
- [ ] 2.2 `ConsumerReconciler`: create each leaf's durables through its domain, with names unique in the deployment; retry with backoff per leaf; create them again when missing.
- [ ] 2.3 `Producer`: bind leaf entries added and removed at run time, pull into `sr.leafread.<domain>.` inboxes, and find the entry from the inbox.
- [ ] 2.4 Refuse to acknowledge a reply subject outside the entry's own durable. Drop and count a subject outside its filter.
- [ ] 2.5 Row identity from domain, stream creation time, stream and sequence. Test that two leaves with the same sequence, and one leaf with a replaced store, produce distinct rows.
- [ ] 2.6 BMP projector: compare sequences only within one source.

## 3. Grants
- [ ] 3.1 Replace the managed leaf's `>` grant with the list of design.md D4, generated from the site's collectors.
- [ ] 3.2 Add core's grants in the chart, Compose and packages.
- [ ] 3.3 Test a synthetic site with every collector type under the new grant, and fail on any permission violation in the hub's or the leaf's NATS log.
- [ ] 3.4 Test against a real broker that a leaf client cannot add to a hub stream, acknowledge a hub consumer, delete another leaf's stream or durable, or publish to another leaf's inboxes.

## 4. Switch
- [ ] 4.1 Switch each eligible leaf in the order of design.md D8, one at a time, resuming after a core restart at any step.
- [ ] 4.2 Test a switch under load: every message stored, and none crossing live after the leaf has reconnected.
- [ ] 4.3 Check whether BMP events that crossed live before the switch create second rows when they are read again. If they do, give them a content-based identity first.

## 5. Bundles, limits and status
- [ ] 5.1 Give every generated leaf configuration, the packaged template and the unmanaged trap collector configuration the site's own domain.
- [ ] 5.2 Leaf stream sizes and ages as stored edge site settings with code defaults, carried in every collector bundle and applied by flowgger, trapd, otel, flow-collector and bmp-collector.
- [ ] 5.3 Status, waiting count and expired-unread count on the edge site page and its API; the two events.
- [ ] 5.4 Show the waiting count in the revoke confirmation.

## 6. Proof
Each test runs a real hub and leaf on the shipped NATS versions, waits for a signal and not for a time, and has an explicit failure branch.
- [ ] 6.1 Extend the hub and leaf harness of `//integration_tests/edge_record:nats_certificate_revocation_test`, including its local authorization and certificates, which the design tests did not cover.
- [ ] 6.2 Messages stored during a link cut arrive once, with a hub restart during the cut. Show that the test fails on the code before this change.
- [ ] 6.3 The leaf's process is killed under load; the leaf's store is replaced; the telemetry store is down while the leaf receives.
- [ ] 6.4 Messages that expire on the leaf during a cut are counted and raise the event.
- [ ] 6.5 200 leaves, most idle and some unreachable: record core's CPU, memory and pull rate, and show that hub streams are not delayed.
- [ ] 6.6 On a non-production leaf, repeat the check that found the defect: one marked message before, during and after a link cut, each looked up in ServiceRadar.

## 7. Documentation and follow-up
- [ ] 7.1 Update `docs/local-leaf-certificate-policy.md`, which says no leaf-to-hub delivery is established, and the edge onboarding pages.
- [ ] 7.2 Point `add-snmp-trap-engine-and-mib-library` task 6.14 at task 3.1 when it is done, and close task 4.3 of `add-hosted-edge-leaf-connectivity` for managed leaves.
- [ ] 7.3 Add the gate cases of section 6 to `add-rust-telemetry-writer`.
- [ ] 7.4 File an issue for signals that cross a leaf without being stored there: MQTT camera events and Falco alerts.
