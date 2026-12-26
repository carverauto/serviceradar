# Tasks

Each task is at least one pull request. Sections 2 to 5 give readable traps with
today's daemon. Section 6 can run beside sections 4 and 5. Section 7 needs 6,
section 8 needs 3 and 5, and section 9 needs 4.

## 1. Settle the unknowns

- [x] 1.1 Run `mib-rs` on the Cisco SMIv2 set, a multi-vendor set and hostile files. Result: accepted with named fixes, in a separate limited process (Decision 3).
- [x] 1.2 Measure bulk loads into one StarRocks pod. Result: bulk writes work; EventWriter is the first limit (Decision 10).
- [ ] 1.3 Measure receive only, before building on it: one worker at 83,334 and 250,000 datagrams per second. Record datagrams per call, CPU, drops and the granted buffer size.
- [ ] 1.4 Test the source-address filter on a real kernel as a non-root user, for IPv4, IPv6 and IPv4 on an IPv6 socket.
- [ ] 1.5 Check that an object written by core's NATS client can be read by `async-nats`.
- [ ] 1.6 Record today's trapd throughput, CPU, allocations per trap and loss in a synthetic storm as the baseline.

## 2. Stop losing data, with today's daemon

- [x] 2.1 Stop trapd sending the community string. Remove it from the seeded rule, from core for older daemons, and from every reader. Treat `snmpTrapCommunity` varbinds as secret.
- [x] 2.2 Map SNMPv1 traps to a trap OID (RFC 3584) and keep their header fields.
- [x] 2.3 Keep exact bytes and the type for each varbind, except `snmpTrapCommunity`, and mark partly decoded traps. After a varbind that cannot be decoded, record its position and the number of bytes left, never the bytes. Never publish, store or log raw packet bytes.
- [x] 2.4 Do not exit on a publish error. Count received, malformed, published and failed traps.
- [ ] 2.5 Confirm that #7823 (a store outage or overload never discards telemetry) is released before trap volume grows.
- [ ] 2.6 In the writer, match each distinct trap source address in a batch to a device by address and partition, confirmed addresses only, taking the partition from the trap subject on the new subject and never from a header, and store `attributes.device_uid`. The Rust writer matches against a snapshot of confirmed device addresses that core publishes. A failed lookup never fails the batch. Test a trap page, a promoted event, overlapping addresses in two partitions and an unknown source.
- [ ] 2.7 Change the trap service default to `externalTrafficPolicy: Local`, with a chart test and an upgrade note.
- [ ] 2.8 Add a trap sources page from stored rows: source, device, last trap time and count, with the address that devices must send to.
- [ ] 2.9 Correct `docs/docs/snmp.md`: how to confirm delivery, what sets severity, and how to keep the source address on Compose and behind a gateway.

## 3. Compiler, catalog and MIB releases

- [ ] 3.1 Offer the [parser fixes](../../../third_party/rust_patches/mib-rs-0.10.0/README.serviceradar.md) upstream. The catalog crate, pinned parser copy and regression tests are in place.
- [x] 3.2 Add the compiler binary with its own process limits and checks before compiling. Test the hostile files, and fuzz it.
- [x] 3.3 Add the catalog writer, validating reader and longest-prefix lookup, including plain nodes. Test unknown OIDs, damaged files, repeatable output and name precedence.
- [x] 3.4 Report modules that load nothing, missing imports, unresolved objects, names defined twice and conflicting OIDs, each with file, line and reason.
- [ ] 3.5 In `serviceradar-mibs`, define packs, add the enterprise numbers and the severity file, and add a check that every file matches the manifest.
- [ ] 3.6 Add its release workflow: compile, sign the index, publish. Create the signing key, recovery key and tag policy.
- [ ] 3.7 Pin a MIB release here by digest and include its files in the trapd, core and web-ng images and the trapd packages. Record image size, load time and memory, and set trapd's memory limit from them.

## 4. Names in the UI

- [ ] 4.1 Add the migration for catalogs, modules and objects. Core imports the shipped detail file at start-up. Every core and web-ng node loads the hot file with a supervised loader that reloads on PubSub.
- [ ] 4.2 Translate the message, trap and varbinds of untranslated rows wherever they are read, including lists.
- [ ] 4.3 Rebuild the trap detail page: name, description, decoded varbind table, device link, and OIDs on request.
- [ ] 4.4 Show names first, each with a rendering test, on: the log list and stream, events and alerts promoted from traps, the device page Object ID, device enrichment rules, and the SNMP target and OID template editors.

## 5. MIB browser and uploads

- [ ] 5.1 Add the MIB browser with tree, search and stable addresses, the `snmp.mibs.view` permission and a navigation entry.
- [ ] 5.2 Check the Type and Mode dropdowns and the template search box in the SNMP editors, which look broken from the code, and fix them with LiveView tests.
- [ ] 5.3 Add the MIB picker to those editors. It sets OID, name, type, retrieval mode and delta.
- [ ] 5.4 Add the migration and resources for uploaded modules, the `settings.snmp_mibs.manage` permission and audit entries.
- [ ] 5.5 Run the compiler for an upload and write the operator layer, which readers look up before the shipped catalog. Refuse an operator layer over its size limit on the upload page with a clear message. Test archive paths, limits and a killed process.
- [ ] 5.6 Add the settings page: upload, module list, report, activate, replace, remove and roll back.
- [ ] 5.7 Set or reset a notification's severity in the browser, with permission and audit.

## 6. Trap engine

- [ ] 6.1 Create `rust/snmp-trap`: decoder, translator, batcher and inform tracker as state machines without I/O. Property-test the decoder against `snmp2`.
- [ ] 6.2 Create the UDP part of the shared receive crate with the socket backend, granted buffer size and drop total. Set the default worker count from 1.3; more than one worker needs 1.4.
- [ ] 6.3 Extract the publish crate from `rust/flowgger` (task 4.2 of `refactor-collectors-onto-shared-ingest-pipeline`) with a selectable retry limit, and add zstd batches. If the crate has no such mode, add an option there that keeps at most one unacknowledged batch per partition and block and runs blocks in parallel.
- [ ] 6.4 Add the disk spool with volume, size setting, sync, replay, shutdown flush and grace period. A block with spooled batches publishes those first, oldest first, and its new batches join the end of its spool. Test a lost acknowledgement followed by a ten-minute outage, a retried batch with a later batch of the same block, and a spool that drains while new traps for that block arrive.
- [ ] 6.5 In core, create and reconcile stream `SNMP_TRAPS` on `traps.snmp.v1.<partition>.b<block>` and its per-block consumers across partitions; the writer only binds to them. Add a budget entry in every JetStream profile, `compact` included, the Compose presets and the packaged settings. In `tenant-2g`, `compact` and `medium` take the trap stream, the operator layer bucket and its pointer bucket from `events`, and set the exact sizes with the render check once the operator layer has been measured. Encode partition names reversibly into one safe subject token. Test the encoding round trip, that the writer takes the partition from the subject and ignores `Sr-Agent-Id` and `Sr-Partition`, and that the subject never reaches EventWriter's default batcher.
- [ ] 6.6 Grant the trap and metrics subjects, each trap receiver only for its own partition's trap subjects. Deny `traps.snmp.v1.>` to every identity with a wildcard publish grant: the chart's `serviceradar-tools` and `O=ServiceRadar` users, the shared Compose and packaged platform credential, and the edge leaf until 6.14. Chart: replace trapd's broad `$JS.API.>` grant. Compose and packages: give trapd its own credential, because the shared one is denied trusted subjects. Test each identity against a real broker, including a refused publish for each wildcard identity.
- [ ] 6.7 Store the record in Decision 11. Test that StarRocks and CNPG rows match.
- [ ] 6.8 Answer informs after durable storage, and store a retransmitted inform once.
- [ ] 6.9 Add the allocation gate and a scripted, seeded test source that covers loss, duplicates, broker outage and restart.
- [ ] 6.10 Publish trapd metrics. Show them, the queue backlog and its age on the collector page.
- [ ] 6.11 Raise one event when all trap traffic stops for the configured period.
- [ ] 6.12 In the release of 6.14, stop offering the trap subject in the rule editor, show the notice for custom trap rules, and list enabled rules affected by the new severity.
- [ ] 6.13 After 6.14, verify delivery from a real managed leaf through a ten-minute disconnection.
- [ ] 6.14 Prerequisite: the separate security change that replaces the edge leaf's `publish: [">"]` with a complete list of the subjects a leaf forwards. It is separate because the broker lets any matching deny win, so a leaf that keeps `>` cannot be limited to its own partition's trap subjects, and the list touches every edge collector. After it lands, add only the trap subjects of the leaf's own partition to that list. With it, add the edge trap receiver's grant in all four edge permission and bundle generators, and switch hub and edge receivers to the new subject and format together, in one release. Test against a real broker that a leaf cannot publish another partition's traps. trapd has one output format: tasks 6.1 to 6.12 do not change what a deployed trapd publishes, and until this release every trapd keeps today's behaviour on `logs.snmp`.

## 7. Bulk storage and the load test

- [ ] 7.1 In `serviceradar-telemetry-writer` (`add-rust-telemetry-writer`), consume the trap stream with row, byte and age load limits, its own concurrency and its own share of load admission. Build no trap batcher in Elixir; until the Rust writer is released, EventWriter stores the trap stream with its existing Logs path.
- [ ] 7.2 Publish from core the snapshot of confirmed device addresses by partition that the Rust writer uses for task 2.6, and test a trap stored by the Rust writer with an overlapping address in two partitions.
- [ ] 7.3 Store traps with the Rust writer at rising rates for at least one hour on shared storage with three compute nodes, and on CNPG. Record rows per second, CPU, table versions and stored size. Apply the gate in Decision 10.
- [ ] 7.4 Only if 7.3 fails: add the separate trap table, or improve the Rust writer's load encoding or replica count, whichever limit was reached, and measure again.
- [ ] 7.5 Load-test the whole path in a disposable namespace: 83,334 traps per second for 30 minutes, 250,000 per second for 60 seconds, and loss of a pod, a broker node and the warehouse. Record stream and spool sizes, loss at each point and drain time.

## 8. Catalog updates

- [ ] 8.1 Add the operator layer object bucket and pointer with a size limit per version, budget entries, grants for core and trapd in the chart, Compose and edge generators, and keep only the current and the previous version.
- [ ] 8.2 Give trapd a writable state directory in the chart, Compose and the systemd unit. Activate, verify, cache and roll back catalogs there.
- [ ] 8.3 Add scheduled and on-demand sync from `serviceradar-mibs` in core, with the offline bundle upload. When the egress proxy refuses the host, the UI names it.
- [ ] 8.4 Test an altered index, an older index, an interrupted download, and operator modules kept across an update.
- [ ] 8.5 Extend distribution to edge sites after tasks 2.1 to 2.3 of `refactor-collectors-onto-shared-ingest-pipeline`.
- [ ] 8.6 Core uses a library update at once. Distribute it to trapd through its own bucket, with a budget entry, only in `small` and larger profiles, taking it from `events` in `medium`. In `tenant-2g` and `compact`, the update page says that trapd gets it with the next image. Test both.

## 9. SNMP walker

- [ ] 9.1 Add the walk messages to the protocol and forward them in the agent gateway, with a capability flag for both.
- [ ] 9.2 Add the agent walk loop. Test a complete subtree, SNMP errors, timeout, a non-increasing OID, a row larger than a page, SNMPv1 and cancel.
- [ ] 9.3 Add the core session process and the `devices.snmp.walk` permission, checked on open and on every page. Test page close, agent loss and an older agent.
- [ ] 9.4 Add the credential grant and the agent's own address check.
- [ ] 9.5 Add the walker page and the device page action, with names and decoded values.

## 10. Finish

- [ ] 10.1 One release after 6.14 ships, stop evaluating Zen for `logs.snmp`. Remove `snmp_severity` and the trap passthrough rule and template, and stop seeding them. Test that JSON on `logs.snmp` is still stored.
- [ ] 10.2 Update user documentation: sending traps, node settings, loading MIBs, browsing, walking, and the measured rates for each profile.
- [ ] 10.3 Run `openspec validate add-snmp-trap-engine-and-mib-library --strict`.
