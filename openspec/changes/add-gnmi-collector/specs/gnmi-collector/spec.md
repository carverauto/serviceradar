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

### Requirement: Transport selection by measurement
The collector SHALL use automatic transport selection with portable readiness I/O fallback at runtime, without an operator-facing backend override, and SHALL evaluate a Linux io_uring adapter via explicit selection in the comparison harness under the same TLS, gRPC, mapping and PubAck workload before selecting a platform default.

#### Scenario: Restricted runtime
- **WHEN** the collector starts on a runtime where io_uring setup is unavailable
- **THEN** automatic selection falls back to portable readiness I/O and reports the active backend without requesting extra privileges

#### Scenario: Harness backend reporting
- **WHEN** the comparison harness runs a paired benchmark selecting portable readiness I/O and Linux io_uring
- **THEN** each run reports the actual active backend and a run that falls back to portable readiness I/O is never counted as io_uring

#### Scenario: Cancellation with pending I/O
- **WHEN** a session closes while the kernel still holds an operation
- **THEN** buffers remain unavailable for reuse until final completion and no late data reaches the replacement session
