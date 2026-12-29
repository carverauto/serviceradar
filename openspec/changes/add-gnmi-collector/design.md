## Scope

Use the [OpenConfig gNMI service definition](https://github.com/openconfig/gnmi/blob/master/proto/gnmi/gnmi.proto)
and [protocol specification](https://github.com/openconfig/reference/tree/master/rpc/gnmi).
Pin proto and extension imports by revision and digest for Cargo and Bazel.

```
control plane -- authenticated assignment + expiring grant --> worker
device -- TLS / HTTP2 / SubscribeResponse --> worker-local borrowed view
       --> profile match --> pooled MetricBatch --> JetStream metrics
       --> Rust writer --> timeseries_metrics --> SRQL
```

All collection, normalization, publication and writer work runs in Rust.
Reuse platform control-plane services for their existing responsibilities.
Start with a hub-connected collector that can reach the device and JetStream.
Defer disconnected leaf deployment, dial-out, Set, Get, ONCE/POLL, arbitrary
YANG discovery and a new UI. Keep raw metrics forwarding disabled on leaf links.

## 1. Assign targets before opening sockets

Expose assignment create/update, disable and status through a shared domain
service and authenticated RBAC-protected HTTP/JSON API. Authorize reads,
changes and credential use separately. Audit changes and validate target
scope, endpoint, TLS server name and trust policy, profile, allowed paths,
modes, positive sample periods, heartbeat and budgets. Expose revision,
sync, last update, last PubAck, gaps and redacted failure state per target.
Register narrow scopes and SRQL projections where applicable.

Core grants one collector a revisioned, expiring assignment per partition
and inventory device. Use managed mTLS to fetch and renew it. Reject
overlaps. On replacement stop the old session, drain within its authority
or count unpublished work, then release ownership. Wait for release or
expiry before reassignment. On expiry or revocation stop reads and new
publishes, account for outstanding sends and discard secrets. A late
completion cannot advance the new generation.

Use a native `gnmi` credential descriptor, username/password over verified
TLS, purpose `gnmi_subscribe`, encrypted `platform.network_credential_secrets`
and target/edge-scoped rules. Extend broker grants and usage/deletion guards
for this consumer. Bind redemption to the authenticated component, assignment,
device, endpoint and expiry. Retrieve material into memory only and replace
the session on rotation. No device secrets in deployment values, environment,
logs, telemetry, assignment documents or files. Keep workload and NATS
credentials separate. Missing or ambiguous authorization fails closed.

## 2. Separate protocol decisions from I/O

A Rust step function takes monotonic time, observation wall time as needed,
generation and an input. Inputs include configuration, connection results,
response frames, deadlines, publish credit and PubAck outcomes. Return bounded
commands for dial, Capabilities, Subscribe, read credit, batch handoff,
close and timers. The caller supplies jitter and IDs. No sockets, executor,
global state, blocking waits or clock reads in the core. Replay the same
inputs in a simulator. Keep gRPC framing, HTTP/2 flow control and TLS in
tested adapters.

Use one OS thread and current-thread Tokio runtime per selected CPU within
the deployment budget. Bind to the selected CPU where supported. Assign
targets deterministically over active workers by stable device identity.
One owner holds its sessions, timers, path tables, arenas, queues, NATS
connection and acknowledgements. No shared mutable target map, work stealing,
cross-core sample queue or central publisher. Use bounded control messages
and local statistics. Rebalance via the same stop/drain handoff. This follows
the writer's worker pool and uses Arancini's affinity approach without
Monoio or a shared bridge.

Start with tonic/h2, rustls and the workspace NATS client. Use generated
bindings for requests, capabilities and a reference decoder. Hand complete
size-limited response bytes from the gRPC codec to a checked protobuf reader.
Extract the writer's borrowed wire primitives where practical. Match prefix
and relative PathElem spans against compiled paths. Skip unknown fields
safely, check lengths, UTF-8, nesting and element/key counts before allocation.
Differentially test against generated bindings. Disable compression initially.

Borrow path and value spans for one step. Encode directly into reusable
worker-local storage with stack scratch for decimal integers. Copy only
bounded data needed beyond the frame. Freeze completed bytes and retain
backing storage through the last publish reference, including retries.
Charge retained capacity to the budget. This adapts Longshore's buffer
lifetimes. TLS, split frames and translation to a different protobuf require
real work. Zero-copy here means borrowing within a stage, with no per-leaf
owned tree or retry re-encode.

## 3. Read a small profile

After Capabilities confirms PROTO and the required model, request STREAM
with initial values, SAMPLE for counters and SAMPLE or ON_CHANGE for gauges.
Use a sync deadline and a heartbeat deadline when configured. Process initial
values normally. Only a true sync_response marks the snapshot complete.
Quiet ON_CHANGE without heartbeat is valid. On EOF, timeout or retryable
status mark a gap, close and resubscribe with capped exponential backoff
and jitter. Clear sync and transient state and request a new snapshot.
Permanent auth, certificate, path or encoding errors remain visible until
corrected. Never fall back to cleartext, JSON or JSON_IETF. Capabilities
alone cannot prove that a path/mode works.

Resolve prefix and relative path structurally. Accept the profile's OpenConfig
origin or its configured default when omitted. Reject conflicting origins
or target assertions. Require exactly one nonempty, bounded interface name
key unchanged by the writer's tag-value trimming, independent of how the
path is split. Reject empty or trim-changing interface names instead of
trimming them, and never split a key on slashes.
Under `/interfaces/interface[name=*]/state` the first mappings are

| Leaf | Metric name | Semantics |
| --- | --- | --- |
| `counters/in-octets` | `gnmi.interface.in_octets` | uint64 cumulative monotonic sum, bytes |
| `counters/out-octets` | `gnmi.interface.out_octets` | uint64 cumulative monotonic sum, bytes |
| `mtu` | `gnmi.interface.mtu` | unsigned gauge, bytes |

Require TypedValue.uint_val in range for each leaf. Carry the normalized
double and exact decimal `raw_value` with UINT64 type, width 64 for counters,
unit `By` and observed device time in nanoseconds. Never compute rates or
infer a reset anchor from reconnect. Reject missing, nonpositive or
out-of-store-range timestamps. Record receipt and emission separately.
Count coalesced updates without fabricating intermediate values. Deletes
invalidate matching cache entries, never write zero or erase history.
Count unmapped or invalid values without logging payloads. For an atomic
notification validate and fit the entire group before emitting any of it,
otherwise reject the group and report a gap. This is a metrics projection
without device tree reconstruction or cross-row transaction guarantees.

Use fixed names and a stable `interface` point attribute that is nonempty
and unchanged by the writer's tag-value trimming, enforced identically at
the shared collector and writer profile validation boundary so distinct
accepted keys cannot collapse onto the same series key. Bound distinct
interfaces per target, key bytes and merged tags below the writer's 128-key
limit. Reject empty, trim-changing or excess keys visibly without trimming,
truncating or collapsing keys. Keep timestamps, revisions, worker identity
and batch IDs out of dimensions. The writer excludes source and producer
tags from series identity, so the metric namespace matters. Leave unknown
interface IDs unset.

## 4. Publish with bounded credit

Build one target and revision per batch. Populate schema_version and
payload_kind with "serviceradar.metric.v1", source "gnmi", producer_kind
"collector", assigned producer_id, partition and canonical device_id.
Keep agent, gateway and address fields empty for this direct route.
Use an opaque unique ingress_id per batch as Nats-Msg-Id.

Use the reconciled metrics stream and physical subject
`metrics.v1.bNNN.gnmi.<partition>.<collector>.<device>`. NNN is the
three-digit result of telemetry-proto's block_for_key over the canonical
device ID (000-127), independent of worker count. Encode the final three
nonempty tokens as unpadded base64url of their UTF-8 bytes with explicit
length limits. Give the authenticated component only its assigned subjects
and reply inbox access. Reconcile exact grants on assignment changes,
exclude other publishers including broad wildcard users from this prefix
and test the effective ACL. Core owns stream and consumer setup. Use
configuration from core for stream limits and expected stream, verify
the PubAck and fail closed on mismatch or unavailable acknowledgements.

Adopt the publish library in refactor-collectors-onto-shared-ingest-pipeline
per worker, extracting the reusable publisher if still pending. Flush on
first of count, encoded byte limit or age, including when traffic stops.
Start experiments at 256 points, 256 KiB or 100 ms. Clamp bytes to the
broker and stream ceiling less headers. Reject oversized individual points
or atomic groups. Bound worker memory by admission limits for sessions,
HTTP/2 windows, frames, series cache, partial batches, queued and in-flight
bytes and counts including client buffers. Reserve per-target credit and
schedule fairly. Pause reads at high water and resume below low water.
Continue driving timers, other targets, control frames and PubAcks.
Cancel and resync a stalled target at the configured deadline.

Allow one outstanding batch per target initially, concurrent across targets.
Retry uncertain sends with the original frozen bytes, subject and ID inside
the duplicate window. Never count a socket write as a PubAck. On exhaustion,
shutdown deadline or lost authority count unconfirmed batches and points,
report a gap and require fresh synchronization before resuming. PubAck is
the durability boundary. A process crash before it can lose samples and
a subsequent snapshot cannot reconstruct missed transitions. Report a
discontinuity on restart. No disk spool or exactly-once device guarantee.

## 5. Validate at the writer boundary

The existing sharded METRICS binding in rust/telemetry-writer/src/worker/routing.rs
and Core's StateStreamSpec.Durables match the versioned subject. A new
unversioned deep metrics root would miss legacy filters. In the Rust writer
validate the physical route before projection. Use the broker-authorized
subject as authority for partition, collector and device. Verify block,
schema, source, identity, allowed fields, dimensions (including a nonempty
`interface` value unchanged by tag-value trimming) and profile semantics.
Reject conflicts, empty or trim-changing `interface` values, and reserved
tags or metadata that could override projection. Ignore agent and partition
headers for this source. Do not trust an alternate subject claiming gNMI. No per-record database lookup.
The authorization at publish time remains valid for queued replay.

Use transforms/metrics to write timeseries_metrics and evaluate rules.
Preserve exact integers in metadata. Existing sink formatting of tags and
metadata stays at the storage boundary. The transport never builds JSON.
Use the existing microsecond timestamp and conflict policy. Two observations
in one series within a microsecond can collide. Do not invent timestamp
offsets or unique tags. Verify this limit on both backends. The profile
does not create SNMP facts or sysmon interface state. Reuse normal writer
retry, commit, candidate publication and dead-letter ordering.

## 6. Portable TCP transport and io_uring qualification outcome

The collector uses portable TCP only through `tonic::transport::Endpoint::connect`
on Tokio's portable readiness I/O, with `TCP_NODELAY`, rustls using AWS-LC,
verified TLS server name and trust roots, negotiated HTTP/2 ALPN, bounded
HTTP/2 connection and stream flow-control windows, and explicit connect/setup
and publish deadlines. There is no multi-backend transport abstraction,
operator-facing backend override, or privileged container/kernel policy
requirement.

A paired Linux ARM64 comparison prototype that evaluated a worker-owned
`io_uring` socket adapter against portable TCP under identical synthetic
TLS, gRPC, borrowed projection and real JetStream PubAck load failed both
the CPU/point and tail-latency qualification gates (which required at least
10% lower median CPU/point at matched throughput with no more than 5% p99
regression). Consequently, `io_uring` was rejected and removed from the
collector, and portable TCP is the sole transport across platforms.

Longshore's buffer-ownership rule still applies at the gRPC message and
`MetricBatch` boundary: borrow complete deframed protobuf slices, encode
directly into reserved worker-local storage, and require zero steady-state
heap allocations in the warmed borrowed mapping loop. Longshore's TLS and
HTTP/2 interfaces can be revisited if a future release exposes negotiated
ALPN and a suitable HTTP/2 client interface without forking TLS or
reimplementing HPACK.

Verify the borrowed protobuf projection and `MetricBatch` encoding path
with Hegel property tests against an independent generated-prost oracle
and Criterion benchmarks over synthetic inputs constructed outside timing
loops, alongside zero-allocation checks and real JetStream integration
tests covering verified TLS, sync, PubAck confirmation, cancellation and
reconnect. Loom applies only when there is production shared
synchronization to model. The portable single-worker path introduces no
custom concurrency or shared mutable state, so no vacuous Loom model is
added. TLA+ applies later at the cross-worker assignment/generation
handoff if warranted.

## 7. Operator data use and interface graphs

A synthetic OpenConfig observation such as
`/interfaces/interface[name=port/1]/state/counters/in-octets` with device
timestamp `observed_at_unix_nano` and typed cumulative `uint64` counter maps
through binary `MetricBatch` into the existing `timeseries_metrics` table
with `metric_type = "gnmi"`, `metric_name = "gnmi.interface.in_octets"`,
`device_id`, `interface = "port/1"`, and the exact decimal `raw_value` in
metadata. No new metric schema or direct database write path is added.

Later UI and query stages add `gnmi` as a telemetry source on existing
`Device details > Interfaces` charts, favorites, and interface drilldown
through the shared authorized HTTP/JSON API and SRQL rather than a
LiveView-only query path. Because `InterfaceLive.MetricsQuery` currently
selects `:snmp` or `:sysmon` by `if_index`, gNMI resolution matches the
device-scoped `interface` tag to inventory interface identity only when the
exact match is unambiguous and preserves slash-containing keys verbatim.
Never invent an `ifIndex` for a gNMI series and never double-count SNMP and
gNMI traffic for the same interface.

Interface tables and charts label the active telemetry source and
observation freshness. Inbound and outbound bits per second are derived at
query time from exact cumulative counter deltas over positive elapsed device
time, never inside the collector. Suppress rate computation across counter
resets, gaps, reconnects, or source switches rather than fabricating zero or
negative spikes. Render utilization only when trustworthy interface speed is
present, and render MTU as a gauge. Acceptance for this stage includes
user-visible query and graph parity checks comparing decoded JetStream
`MetricBatch` payloads, persisted `timeseries_metrics` rows, SRQL responses,
and rendered `Device details > Interfaces` charts.

## 8. Reproducible synthetic capacity validation

Before publishing production sizing guidance, measure capacity with
published, reproducible synthetic workloads rather than private or live
system data. Size offered load as
`points/s = devices * interfaces * sampled leaves / period`, plus an explicit
burst and `ON_CHANGE` allowance.

Publish the synthetic generator version, seed, workload parameters, run
commands, resource limits, broker and storage settings, warmup duration,
and per-run results. Cover one and multiple workers, a few busy targets,
many quiet targets, bursts, and a throttled broker.

Scale measurements in isolated stages so each bottleneck is observable on
its own:
1. Measure devices per worker and per independent collector process.
2. Measure independent collectors per JetStream deployment under real
   `PubAck` confirmation, configured batch size, file storage, and
   replication.
3. Isolate the telemetry writer, StarRocks warehouse, CNPG fallback, and
   concurrent SRQL graph load separately.

Report sustained throughput, p99 end-to-end latency, drops, consumer lag and
backlog, catch-up time across outage and recovery, storage growth,
retention, compaction impact, and concurrent query latency. Define working
capacity as the largest repeated run with zero loss and no growing lag
within a stated latency budget, and publish headroom alongside observed
limits. This specification records the validation plan only and does not
claim a production sizing result.

Apply dimension and interval budgets, batching, rollups, or retention tuning
before architectural changes. Keep JetStream-first ingestion and the
exclusive telemetry backend (StarRocks when enabled, CNPG otherwise). Any
alternate broker or store requires separately approved evidence of a proven
bottleneck plus equivalent replay, durability, observability, and
authorization guarantees.

## 9. Rollout and rollback

Deploy the compatible writer and reconciled grants first. Enable one
assignment, confirm fresh target-specific rows through SRQL and the active
store, then expand. Disable assignments and drain confirmed work before
revoking access and removing the collector. Keep the compatible writer
until the backlog clears. No schema rollback. Detect rejected paths and
PROTO support per device in the lab before advertising support.
