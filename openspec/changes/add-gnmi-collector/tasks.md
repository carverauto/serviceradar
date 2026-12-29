## 1. First Rust vertical slice after approval

The [collector harness](../../../rust/gnmi-collector/README.md) exercises
the single-counter path over portable TCP with a synthetic TLS peer and a
real JetStream broker. It uses `async-nats` directly pending shared
publisher extraction, explicitly rejects delete notifications (including
mixed update/delete notifications) until stateful delete handling lands in
task 3.1, and validates the borrowed protobuf path with Hegel property
tests, zero-allocation checks and Criterion benchmarks. A paired Linux
ARM64 `io_uring` prototype failed the CPU and tail-latency qualification
gates in design section 6, so `io_uring` and multi-backend transport
selection were removed in favor of portable TCP only. The standalone
collector process and shared publisher extraction remain open.

- [ ] 1.1 Pin OpenConfig proto imports, generate Rust bindings and add Cargo and Bazel targets for the sans-I/O library, collector and synthetic TLS test peer.
- [ ] 1.2 Drive one interface counter through Capabilities, STREAM, borrowed decoding, pooled MetricBatch encoding and the shared publisher to a real test JetStream. Decode independently and compare exact values.
- [x] 1.3 Use portable TCP via `tonic::transport::Endpoint::connect` with verified TLS (AWS-LC), ALPN h2, bounded HTTP/2 windows, deadlines, cancellation/reconnect coverage, Hegel property tests and Criterion benchmarks for borrowed projection and encoding (revisiting Longshore HTTP/2 only if ALPN and client interfaces become available).
- [x] 1.4 Evaluate a Linux ARM64 `io_uring` prototype against portable TCP under design section 6. Record the failed CPU and tail-latency qualification outcome, remove `io_uring` completely, and keep portable TCP as the sole transport across platforms.

## 2. Control plane and ownership

- [ ] 2.1 Add validated exclusive assignment, renewal, disable and redacted status via shared services and authenticated RBAC API. Cover allowed and denied calls, audit, relevant narrow scopes and SRQL projections.
- [ ] 2.2 Register the native credential descriptor, scoped rule resolution, broker grants and deletion guards. Exercise wrong scope, rotation, expiry, TLS rejection and log redaction.
- [ ] 2.3 Implement worker placement, generation handoff, per-target credit and bounded shutdown. Replay timed inputs and prove stale completions cannot affect the next owner.
- [ ] 2.4 Provision distinct component identities and exact JetStream permissions. Test real ACL denial, stream limits, PubAck requirements and ordered durable filters against the reconciled topology.

## 3. Complete collector and writer

- [ ] 3.1 Complete the profile and subscription state machine. Exercise sync, silence, heartbeat, reconnect, unsupported encoding, deletes, coalescing, atomic groups, timestamp limits and rejection of empty or trim-changing interface names.
- [ ] 3.2 Differentially test borrowed wire parsing against generated bindings. Fuzz malformed and fragmented frames. Enforce cardinality and memory caps and check the warmed mapping allocation budget.
- [ ] 3.3 Exercise count, size and idle flush, lost PubAck, duplicate window, broker outage, stalled targets, draining and visible gaps. Measure the full matrix again with production limits.
- [ ] 3.4 Validate the physical route and profile (including nonempty, trim-invariant interface names) in the Rust writer before emitting any rows. Cover malformed, forged, trim-changing and replayed batches, rule outputs and confirmed dead-letter delivery.
- [ ] 3.5 Query synthetic counter and gauge series through SRQL against each backend independently. Verify exact raw values, timestamp collisions, nonempty trim-invariant interface separation, no unintended state inputs, inactive store isolation and replay after commit.
- [ ] 3.6 Expose gNMI interface series in the shared authorized API, SRQL queries, and Device details > Interfaces charts, favorites, and drilldown (extending `InterfaceLive.MetricsQuery` beyond `if_index` with unambiguous device-scoped name matching, slash preservation, source and freshness labels, query-time bps with reset/gap/reconnect/source-change suppression, trustworthy-speed utilization, MTU gauge, and query/graph parity checks).

## 4. Packaging and acceptance

- [ ] 4.1 Add opt-in Helm and Compose packaging and multi-architecture builds. Run Rust formatting, clippy and targeted remote Bazel tests for collector, writer and control-plane contracts.
- [ ] 4.2 In an isolated Containerlab topology on the designated lab cluster, use an operator-supplied licensed Arista cEOS image and verified TLS. Check Capabilities, PROTO and actual path support. Record unsupported modes as limitations. A failed subscription cannot count as interoperability.
- [ ] 4.3 After rollout, generate traffic between synthetic endpoints. Compare fresh interface-specific counter changes and MTU to independent device reads, decoded JetStream batches and new SRQL rows. Interrupt the session and broker separately and verify gaps, resync and bounded recovery. Fail on missing, stale, duplicate or misattributed observations.
- [ ] 4.4 Disable the assignment, drain, verify no new publishes, revoke grants and tear down lab resources. Document rollout, limits and rollback. Keep lab names, images, captures, secrets and live values out of source and fixtures.
- [ ] 4.5 Run and publish reproducible synthetic capacity benchmarks across worker, collector, JetStream (real PubAck, batching, file storage, replication), telemetry writer, StarRocks, CNPG fallback, and concurrent SRQL graph load to establish working capacity, headroom, limits, and recovery behavior without live data or unapproved broker or store changes.
