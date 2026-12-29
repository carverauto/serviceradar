## ADDED Requirements

### Requirement: Authorized read-only assignments
The platform SHALL expose audited gNMI assignment management and redacted status through a shared service and authenticated RBAC-protected HTTP/JSON API. The Rust collector SHALL require a current exclusive assignment, verified device TLS and scoped credentials from the unified credential broker.

#### Scenario: Unauthorized or invalid configuration
- **WHEN** the caller lacks permission, assignments overlap, a path is outside the profile or a sample interval is invalid
- **THEN** the change fails without activating a new session

#### Scenario: Secret lifecycle
- **WHEN** a matching credential rule grants access to an assigned device
- **THEN** only the bound component can redeem the current grant for that target and endpoint
- **AND** device credentials remain in memory only outside encrypted credential storage and never appear in configuration, status, logs or telemetry
- **AND** rotation replaces the session and revocation or expiry stops collection and new publishes

#### Scenario: Access fails
- **WHEN** the grant is missing or ambiguous or TLS verification fails
- **THEN** the collector reports a redacted reason and sends no subscription

### Requirement: Deterministic Rust collection on independent cores
The collector SHALL separate a sans-I/O state machine from adapters and run one worker thread per assigned core with exclusive ownership of each target's mutable state and data path.

#### Scenario: Replay without a runtime
- **WHEN** the simulator repeats the same configuration, clock, jitter, IDs, frames, transport errors and acknowledgement inputs
- **THEN** it observes identical commands, deadlines and output bytes without network or clock access by the state machine

#### Scenario: Worker handoff
- **WHEN** a target moves between workers
- **THEN** the previous generation stops before the new one subscribes and stale completions cannot affect the new session
- **AND** neither worker routes samples through a shared publisher or mutable cross-worker queue

### Requirement: Streaming subscription lifecycle
The collector SHALL use Capabilities and read-only STREAM Subscribe with PROTO, initial values, SAMPLE counters and SAMPLE or ON_CHANGE gauges.

#### Scenario: Sync and reconnect
- **WHEN** initial updates arrive before a true sync_response
- **THEN** valid updates are processed while status remains unsynchronized
- **AND** true sync marks the snapshot complete without emitting a point
- **AND** a subsequent disconnect or sync timeout marks a gap and requests a fresh snapshot after bounded jittered backoff

#### Scenario: Quiet gauge
- **WHEN** an ON_CHANGE gauge is synchronized without a heartbeat and remains unchanged
- **THEN** inactivity alone does not trigger a reconnect

#### Scenario: Unsupported subscription
- **WHEN** the target lacks the model or PROTO, rejects the path or supplies JSON values
- **THEN** status identifies the unsupported input without JSON parsing, protocol downgrade or a hot retry loop

### Requirement: Bounded OpenConfig projection
The collector SHALL borrow validated frame spans, resolve structured prefix and relative paths and encode only mapped scalar values directly into pooled serviceradar.metric.v1.MetricBatch protobuf buffers without per-leaf heap allocation in the warmed mapping loop.

#### Scenario: Exact interface series
- **WHEN** equivalent split and complete paths carry a nonempty, trim-invariant interface name containing a slash and an in-octets or out-octets value of 9007199254740993
- **THEN** each path form produces the same interface attribute and corresponding namespaced metric with exact UINT64 raw value, normalized double, device timestamp in nanoseconds, byte unit and cumulative monotonic 64-bit sum semantics
- **AND** a different nonempty, trim-invariant interface yields a distinct series and MTU yields a gauge

#### Scenario: Invalid input and bounded cardinality
- **WHEN** a frame is malformed or a path, key, timestamp, value or series count violates its limit, including an empty or trim-changing interface name
- **THEN** the collector rejects the invalid input with a bounded reason and never trims, truncates or collapses keys, manufactures samples or exceeds its memory budget
- **AND** an atomic notification containing an invalid or oversized member emits no partial group

#### Scenario: Delete and coalescing
- **WHEN** a device deletes a subtree or reports coalesced updates
- **THEN** matching deleted state is invalidated and coalescing is counted without synthetic zeros, interpolated points or removal of historical rows

### Requirement: Bounded binary JetStream delivery
The collector SHALL publish single-target binary batches on authorized `metrics.v1.bNNN.gnmi.<partition>.<collector>.<device>` subjects and count success only on a matching JetStream PubAck. It SHALL never write telemetry to a database or forward a JSON copy.

#### Scenario: Timeout and retry
- **WHEN** a count, byte or age limit closes a batch and its PubAck is lost
- **THEN** retries within the duplicate window reuse the subject, frozen bytes and Nats-Msg-Id while storage remains owned until all references retire
- **AND** a worker change leaves the device block unchanged

#### Scenario: Broker pressure
- **WHEN** a target exhausts queue or in-flight credit
- **THEN** read admission pauses within byte and count bounds while timers, acknowledgements and other eligible targets progress
- **AND** reaching a retry or drain deadline exposes unconfirmed work and a gap without reporting delivery

#### Scenario: Permission separation
- **WHEN** a component attempts to publish outside its assignments or administer streams
- **THEN** the broker denies the operation

### Requirement: Portable TCP transport
The collector SHALL use portable TCP with verified TLS, negotiated HTTP/2 ALPN, and bounded flow-control windows, without Linux io_uring or a backend-selection surface.

#### Scenario: Verified TLS and ALPN h2
- **WHEN** the collector dials an assigned target over portable TCP
- **THEN** it verifies the server certificate against the configured server name and trust roots, requires negotiated HTTP/2 ALPN, and fails closed without connecting on verification failure

#### Scenario: Cancellation and reconnect
- **WHEN** an active subscription step is cancelled or fails before completion
- **THEN** the existing session is discarded so subsequent steps fail closed and a replacement subscription opens cleanly with a fresh snapshot and sync without leaking stale data from the cancelled session

### Requirement: Operator interface graph integration
The platform SHALL expose persisted gNMI interface metrics to Device details > Interfaces charts, favorites, and interface drilldown through a shared authorized API and SRQL without computing rates in the collector or double-counting SNMP.

#### Scenario: Unambiguous interface source and rate rendering
- **WHEN** persisted `metric_type = "gnmi"` counter and MTU series match a device interface unambiguously by exact device-scoped name
- **THEN** charts preserve slash-containing interface keys without inventing an `ifIndex`, label telemetry source and freshness, derive inbound and outbound bits per second from exact cumulative deltas over positive elapsed device time, show utilization only with trustworthy speed, and display MTU as a gauge

#### Scenario: Rate discontinuity suppression
- **WHEN** consecutive gNMI counter observations span a counter reset, gap, reconnect, or source switch
- **THEN** query-time rate derivation suppresses the segment rather than fabricating rates across the discontinuity

### Requirement: Reproducible synthetic capacity validation
The platform SHALL validate gNMI collection, JetStream delivery, writer ingestion, and query capacity with reproducible synthetic workloads before publishing sizing guidance while preserving JetStream-first ingestion and the exclusive telemetry backend.

#### Scenario: Staged synthetic sizing benchmark
- **WHEN** sizing runs exercise synthetic devices across worker, collector, JetStream file storage with replication and real PubAck, telemetry writer, active warehouse or CNPG fallback, and concurrent SRQL graph queries
- **THEN** published working capacity reflects the largest repeated run with zero loss and no growing lag within the latency budget alongside headroom, limits, recovery catch-up, and storage growth without private or live data
