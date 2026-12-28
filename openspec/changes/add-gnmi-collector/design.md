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

## 6. Measure Linux io_uring in the first vertical slice

Build two interchangeable socket adapters for the same Rust gRPC client.
Use a portable readiness baseline (epoll on Linux) and a Linux io_uring
adapter with a ring per worker, batched submissions and completions,
worker-owned buffer pools and cancellation tracked through final completion.
Use an owned-buffer transport below rustls and h2. Account for any copies
needed by AsyncRead rather than assuming a readiness interface lends a
buffer to the kernel beyond a poll. Exercise short reads, partial writes,
cancellation races, buffer exhaustion and reconnect. Feature-probe under
the deployment policy at startup, use automatic selection with portable
fallback when io_uring is unavailable, and report the active adapter. Do
not expose an operator-facing backend override or explicit io_uring startup
failure mode; keep explicit adapter selection scoped to the comparison
harness. No privileged container or kernel policy changes.

Longshore's longshore_tls separates handshake setup from caller-buffer record
processing. longshore_stream drives plain and TLS operations through Io.
Its add-http2 design proposes per-stream rings and returning flow credit as
borrowed ranges are released. Apply that ownership rule at the gRPC message
boundary. Check the actual HTTP/2 implementation and ALPN support again
at implementation time. The merged design alone supplies no client crate.
Evaluate Longshore's UringIo for the socket adapter without forking TLS
or implementing HPACK. File direct I/O has no file here. AF_XDP would put
TCP transport responsibilities below the existing TLS and HTTP/2 stack
into scope without evidence of a packet bottleneck.

On Linux ARM64, compare identical synthetic TLS streams through real
JetStream PubAcks with one and multiple cores, few busy and many quiet
targets, bursts and a throttled broker. Repeat on x86-64 before selecting
defaults there. Hold core budget, peer, certificates, load, batching and
broker settings fixed. Select the portable and Linux io_uring adapters
explicitly inside the comparison harness, report the actual active backend
for every run, and fail or discard any run that falls back to portable
readiness I/O rather than counting it as io_uring. Use at least five paired
runs after warmup. Record the active backend, acknowledged points/core/s,
CPU/point, syscalls, allocations and copied bytes/point, peak retained
memory, p50/p99 receipt-to-PubAck, gaps, retries and stored row parity.
Separate handshake, transport, mapping and broker costs. Require zero steady-state heap allocations in the warmed borrowed
mapping loop with reserved output capacity. Measure the complete path
separately. Proposed default threshold per platform is at least 10% lower
median CPU/point at matched throughput with no more than 5% p99 regression,
no extra loss or ownership errors, and the same memory cap. Otherwise keep
the portable default. No throughput result is assumed.

## 7. Rollout and rollback

Deploy the compatible writer and reconciled grants first. Enable one
assignment, confirm fresh target-specific rows through SRQL and the active
store, then expand. Disable assignments and drain confirmed work before
revoking access and removing the collector. Keep the compatible writer
until the backlog clears. No schema rollback. Detect rejected paths and
PROTO support per device in the lab before advertising support.
