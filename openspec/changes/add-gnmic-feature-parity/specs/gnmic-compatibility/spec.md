## ADDED Requirements

### Requirement: Exhaustive upstream compatibility
The product SHALL track all observable behavior in both pinned upstream revisions, including the command, RPC, format, configuration, pipeline, integration and deployment surfaces in inventory.md. Each item SHALL have a reproducible positive and negative comparison, a documented version scope and a visible pass, failed or blocked result.

#### Scenario: A command or option is missing
- **WHEN** discovery finds an untested alias, option, behavior, adapter or subcase
- **THEN** the report identifies it and the parity gate fails
- **AND** a documented difference alone cannot mark it passed

### Requirement: Multi-target gNMI commands and diagnostics
The Rust client SHALL provide Capabilities, Get, Set, GetSet and Subscribe with every applicable RPC option and global and local flag, including all subscription modes, path, model, extension, encoding, transport and timing controls. It SHALL expose raw prototext inspection in both directions with sensitive fields protected.

#### Scenario: Distinct device outcomes
- **WHEN** a multi-target request succeeds for one target and times out on another
- **THEN** results preserve target, status, exact typed values and exit behavior
- **AND** an uncertain mutation is visible and never blindly retried

#### Scenario: Command configuration and YANG
- **WHEN** a user supplies flags, environment and file settings and opens a path prompt with YANG modules
- **THEN** the resolved non-secret options follow the selected reference version and suggestions respect the schema context
- **AND** invalid fields, ambiguous paths and unsupported flags yield actionable diagnostics

### Requirement: Managed operation boundaries
Managed commands SHALL use authenticated, RBAC-protected shared services and HTTP/JSON APIs, audited target scopes and canonical credential grants. Device mutation SHALL require separate authorization from read-only collection. The product SHALL support TLS and explicit standalone lab non-TLS operation while preserving verified TLS on managed device sessions.

#### Scenario: Unsafe configuration on a managed target
- **WHEN** a caller attempts a write using a read-only assignment, requests non-TLS or supplies inline device credentials
- **THEN** the operation is denied before contacting any device and the response and audit record omit secrets

#### Scenario: Explicit lab transport
- **WHEN** an isolated standalone session explicitly opts into non-TLS with a synthetic target
- **THEN** the lab client can exercise the RPC and cannot redeem a managed grant or silently downgrade another session

### Requirement: Flexible collector topology and dial-out
The collector SHALL support standalone, clustered and chained deployments, runtime target loaders, shared caches, server and proxy operation, embedded gRPC tunnel registration and the separate Nokia SR OS dial-out protocol. It SHALL keep one authorized owner per managed target generation.

#### Scenario: Ownership changes during a stream
- **WHEN** dynamic discovery removes or reassigns a target or a collector fails
- **THEN** the old generation stops publishing, the new owner reconciles state and any collection gap is observable

#### Scenario: Independent dial-out interoperability
- **WHEN** a synthetic gRPC tunnel peer and an SR OS dial-out peer connect to their respective listeners
- **THEN** each protocol authenticates, attributes, delivers and recovers independently
- **AND** an unrecognized peer cannot claim another target

### Requirement: Binary collection and configurable pipelines
The Rust collector SHALL provide the reference inputs, outputs, transformations and actions, including NATS, JetStream, Kafka, Prometheus and InfluxDB. Managed telemetry SHALL enter JetStream in binary form before downstream exports or persistence. Only the active telemetry store SHALL receive native metric rows. Collection, assignment and query SHALL operate without a graph database.

#### Scenario: Independent delivery paths
- **WHEN** a slow external output stalls while native interface counters and unrelated typed paths arrive
- **THEN** bounded queues enforce each delivery policy, account for gaps and preserve independent progress
- **AND** explicit presentation formats do not introduce a JSON round trip into native collection

#### Scenario: Graph services are offline
- **WHEN** an authorized user collects and queries an interface counter while graph services are unavailable
- **THEN** the writer persists the exact series in the selected backend and the API, SRQL and interface chart agree on identity, source and freshness

### Requirement: Disconnected edge delivery
An enabled edge collector SHALL require a bounded local JetStream stream and the assigned domain's acknowledgement. The hub SHALL recover retained edge messages over a single proven path (either independently proven leaf sourcing or a durable per-leaf reader with a persisted cursor and commit-before-ack) with no competing paths, raw metric forwarding denied, independent source identities preserved and local and central progress reported separately.

#### Scenario: Hub outage within retention
- **WHEN** the link fails after an initial confirmed batch and recovers while incoming samples continue
- **THEN** the edge keeps confirming local storage and the hub catches up in source order
- **AND** independent readback verifies each expected sample exactly once by leaf source identity and exposes recovery lag

#### Scenario: Hub restart with empty hub source history
- **WHEN** previously copied messages have left the hub so hub source history is empty, the leaf disconnects while local publication continues, the hub restarts, reconnection begins and a deterministic interruption occurs after successful writer commit and before acknowledgement
- **THEN** the edge keeps confirming local storage, the unacknowledged batch is provably redelivered and the hub recovers the full retained leaf backlog without silently skipping or duplicating samples
- **AND** independent store readback verifies exactly one row per expected sample and leaf source identity in each active telemetry store mode (StarRocks and CNPG) tested independently

#### Scenario: Storage exhaustion or wrong domain
- **WHEN** retention is exhausted or the wrong domain acknowledges the expected stream name
- **THEN** the affected interval is reported as impaired and cannot be described as safely delivered

### Requirement: Comparative qualification and distribution
The project SHALL publish tested multi-platform static binaries, operator and developer documentation, migration guidance, reproducible benchmark results and capacity limits. Every registered comparison SHALL meet the predeclared correctness, resource and performance gates in benchmarks.md before a parity claim.

#### Scenario: One workload misses the target
- **WHEN** any required comparison loses, lacks evidence, has different guarantees or fails its confidence threshold
- **THEN** the result remains visible and blocks the claim even if every other workload wins

#### Scenario: Operators plan a deployment
- **WHEN** operators select a supported platform and sample profile
- **THEN** they can verify and install its binary, reproduce the documented pipeline and inspect measured device and collector limits with storage and recovery assumptions
