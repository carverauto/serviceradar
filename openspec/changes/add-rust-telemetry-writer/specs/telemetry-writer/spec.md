## ADDED Requirements

### Requirement: One writer service stores every telemetry stream
A standalone service, `serviceradar-telemetry-writer`, SHALL be the only consumer that stores telemetry from JetStream, for every stream the EventWriter consumed before this change. `serviceradar-core` SHALL NOT run a telemetry consumer pipeline, and no second implementation of a stream's decode, normalization or storage SHALL remain.

#### Scenario: Core runs no ingestion pipeline
- **WHEN** a `serviceradar-core` replica starts
- **THEN** it SHALL NOT pull from any telemetry source stream
- **AND** it SHALL consume only state inputs, alert candidates and its own control streams

#### Scenario: Every reconciled stream has a consumer
- **GIVEN** the list of streams and durables the coordinator reconciles for the writer
- **WHEN** the stream inventory test runs
- **THEN** it SHALL fail if any of them has no transform bound to it in the writer

### Requirement: Exactly one telemetry backend is written
The writer SHALL write telemetry to StarRocks when StarRocks is enabled and to CNPG when it is not, and SHALL never write a record to both. Flow, flow-attribution and exposure datasets SHALL have no CNPG path. Without StarRocks the writer SHALL acknowledge flow messages, flow-attribution observations and versioned flow-attribution updates (`events.flow.attribution`) without storing them and SHALL count them, and SHALL NOT bind or consume the exposure streams (`EXPOSURE_TRANSITIONS`, `EXPOSURE_DIMENSIONS`, `EXPOSURE_RECOVERY`), whose durables the coordinator does not create without StarRocks.

#### Scenario: StarRocks is enabled
- **WHEN** the writer stores a batch of logs with StarRocks enabled
- **THEN** the rows SHALL be in the StarRocks `logs` table
- **AND** no row SHALL be written to a CNPG telemetry table

#### Scenario: StarRocks is disabled
- **WHEN** the writer stores a batch of logs with StarRocks disabled
- **THEN** the rows SHALL be written to CNPG with `COPY`
- **AND** a redelivered batch SHALL add no row and SHALL NOT fail

#### Scenario: Flows arrive without StarRocks
- **WHEN** a flow batch arrives and StarRocks is disabled
- **THEN** the writer SHALL acknowledge it without storing it and SHALL count the records as unstored

#### Scenario: Exposure without StarRocks
- **GIVEN** StarRocks is disabled
- **WHEN** a writer replica starts
- **THEN** it SHALL NOT bind or consume any exposure stream
- **AND** it SHALL report ready without the exposure durables

### Requirement: Writer replicas are interchangeable
The writer SHALL run as any number of identical replicas with no coordinator, no leader and no setting that states the replica count. Adding a replica SHALL add capacity without a configuration change, and no limit SHALL be derived from a replica count.

#### Scenario: Scaling out under load
- **GIVEN** one writer replica consuming a synthetic load
- **WHEN** the Deployment is scaled to three replicas
- **THEN** all three SHALL consume without any setting being changed
- **AND** every record SHALL be stored exactly once

#### Scenario: One replica is down
- **GIVEN** three replicas configured and one not running
- **WHEN** the remaining two consume
- **THEN** their in-flight and load bounds SHALL be the same as with three running

### Requirement: A stopping replica hands its work back
On a termination signal a writer replica SHALL stop pulling, flush its pending loads, acknowledge what committed, release its block leases as planned handoffs and return every message it still holds with an immediate negative acknowledgement, so that no message waits for an acknowledgement timeout.

#### Scenario: Rolling restart
- **GIVEN** three replicas consuming a synthetic load with per-record ids
- **WHEN** the Deployment is restarted one replica at a time
- **THEN** no record SHALL be lost or stored twice
- **AND** no message SHALL remain undelivered for longer than the handoff bound in the capacity documentation

#### Scenario: A replica is killed
- **WHEN** a replica is killed while it holds unacknowledged messages
- **THEN** those messages SHALL be redelivered to another replica after the acknowledgement timeout and stored once

### Requirement: The writer never changes JetStream topology
The writer SHALL only bind to streams and durable consumers that already exist, and SHALL NOT create, update or delete one. Its NATS identity SHALL lack the permission to do so. A durable that is missing SHALL be retried with backoff, and the replica SHALL report not ready until it is bound. A durable that is not expected in the active configuration, such as an exposure durable without StarRocks, SHALL NOT be waited for. One coordinator-only reconciler in `serviceradar-core` SHALL remain the only component that creates and reconciles those streams and durables.

#### Scenario: The writer starts before its durables exist
- **GIVEN** a writer replica started before the coordinator has reconciled
- **WHEN** it looks for its durables
- **THEN** it SHALL report not ready and retry
- **AND** it SHALL bind once the reconciler has created them

#### Scenario: A topology request is refused
- **WHEN** the writer's NATS identity sends a stream or consumer create request
- **THEN** the server SHALL deny it

### Requirement: Pulls never strand capacity
The writer SHALL settle every pull request when the server ends it, when its batch is complete or when it expires, and SHALL NOT keep capacity reserved for a pull that will deliver nothing more.

#### Scenario: A pull returns part of its batch
- **GIVEN** a pull for 64 messages when 3 are available
- **WHEN** the 3 are delivered and more messages are published
- **THEN** the writer SHALL request and receive them without waiting for a stale-pull timeout

### Requirement: State inputs and every table complete before acknowledgement
The writer SHALL acknowledge a source message only after every table that holds rows derived from it has committed and every alert candidate and state input derived from it has a publish acknowledgement.

#### Scenario: A message spans two tables
- **GIVEN** an OpenTelemetry metrics message whose rows go to two tables
- **WHEN** one table's load commits and the other is still pending
- **THEN** the message SHALL remain unacknowledged

#### Scenario: A state input is refused
- **WHEN** the state input stream refuses a publish because it is full
- **THEN** the writer SHALL retry that publish in place
- **AND** the source message SHALL remain unacknowledged and SHALL NOT be negatively acknowledged for that reason

### Requirement: Every writer durable retries without a delivery limit
Every durable the writer consumes SHALL have an unlimited delivery count with a back-off list, and the writer SHALL send in-progress acknowledgements for a message it still holds, so that a store outage or overload of any length neither terminates a message nor redelivers work that is still in hand.

#### Scenario: An outage outlasts the back-off list
- **GIVEN** the telemetry backend is unavailable for 30 minutes
- **WHEN** it recovers
- **THEN** every message accepted during the outage SHALL be stored
- **AND** no message SHALL have received a terminal acknowledgement

#### Scenario: The store reports overload
- **WHEN** a load fails with an overload response
- **THEN** the writer SHALL retry it after a pause and SHALL lower that dataset's concurrent loads

### Requirement: A rejected record is isolated and kept
When the telemetry backend rejects a load for its data, or filters rows out of a load it accepts, the writer SHALL isolate the source messages responsible, store the rest, and copy each isolated message to a dead-letter stream with its original bytes, headers and reason. A message that cannot be decoded SHALL be copied the same way. The source delivery SHALL be ended only after that copy has a publish acknowledgement.

#### Scenario: One bad message in a load
- **GIVEN** a load built from 1,000 messages of which one holds a value the table rejects
- **WHEN** the load is rejected
- **THEN** the rows of the other 999 messages SHALL be stored
- **AND** the one message SHALL be in the dead-letter stream with its reason

#### Scenario: The dead-letter stream is unavailable
- **WHEN** the dead-letter copy cannot be published
- **THEN** the source message SHALL remain unacknowledged and the copy SHALL be retried

### Requirement: Committed work is not redone
When the work of one message or batch divides into units that commit independently, the writer SHALL treat each committed unit as done and SHALL retry only the units that failed. Contention between replicas that is expected in normal operation SHALL be counted and SHALL NOT be logged as a warning.

#### Scenario: One exposure bucket is busy
- **GIVEN** an exposure batch covering 16 device buckets, one of them held by another replica
- **WHEN** the batch is processed
- **THEN** the 15 buckets that load SHALL be complete and SHALL NOT be loaded again
- **AND** only the busy bucket's records SHALL be retried
- **AND** no warning SHALL be logged for the busy bucket

### Requirement: Load admission follows the store
The writer SHALL bound concurrent loads per dataset from the store's own responses, raising the bound after sustained success and lowering it on an overload response, within limits set in CNPG runtime settings. One dataset's loads SHALL NOT wait behind another dataset's loads.

#### Scenario: A slow dataset does not block the others
- **GIVEN** loads into the flow table are slow
- **WHEN** log and metric loads are ready
- **THEN** they SHALL be sent without waiting for a flow load to finish

#### Scenario: Sustained success raises the bound
- **GIVEN** a dataset whose loads have succeeded for the configured run
- **WHEN** more rows are waiting than its loads carry
- **THEN** the writer SHALL allow one more concurrent load, up to the configured maximum

### Requirement: Loads are replay-safe
A load SHALL be labelled with a digest of the exact bytes it sends, and a retry SHALL send the same bytes under the same label. A load whose outcome is unknown SHALL be resolved by reading its state before the writer acknowledges or retries.

#### Scenario: A load response is lost
- **GIVEN** a load that committed but whose response did not arrive
- **WHEN** the writer retries
- **THEN** the rows SHALL be stored once
- **AND** the source messages SHALL be acknowledged

### Requirement: No store or core query on the record path
A transform SHALL NOT query CNPG, StarRocks or `serviceradar-core` per record. The only reads on the ingestion path SHALL be the seasonal disposition read that `alert-evaluation` requires at route time, and a version or fence read that a dataset's documented protocol requires, issued at most once per flush. Every other lookup SHALL come from a versioned snapshot that core publishes, which the writer verifies by digest, builds off the record path and swaps in atomically. The writer SHALL keep the last valid version when an update is invalid or unavailable, SHALL report each snapshot's version and age, and SHALL NOT report ready before it holds a valid copy of every snapshot its enabled datasets need.

#### Scenario: A flow row needs a vendor name
- **GIVEN** a flow record with source MAC `00:00:5E:00:53:01`
- **WHEN** the writer enriches it
- **THEN** the vendor SHALL come from the OUI snapshot
- **AND** no database query SHALL be issued

#### Scenario: A snapshot update is corrupt
- **WHEN** a published snapshot fails its digest check
- **THEN** the writer SHALL keep using the previous version
- **AND** health SHALL report the rejected version

### Requirement: Rule matching has one implementation
Rule compilation and matching for stateful and promotion rules SHALL be implemented once, in a library that the writer links and that `serviceradar-core` calls wherever it must match a record. A rule change SHALL reach every writer replica as a new rule-set version, not by a timed refresh.

#### Scenario: Preview and routing agree
- **GIVEN** the golden rule traces
- **WHEN** they are evaluated through the writer and through core's rule preview
- **THEN** both SHALL select the same rules for every record

### Requirement: Normalization runs once and only where it applies
The writer SHALL run Zen only on records that no collector normalized, SHALL evaluate a rule only when the rule's guard matches the record, and SHALL use a native implementation of a bundled rule only while the active rule's digest equals the bundled rule's digest.

#### Scenario: A guard does not match
- **GIVEN** a rule whose guard requires a field the record lacks
- **WHEN** the record is normalized
- **THEN** the rule SHALL NOT be evaluated
- **AND** the output SHALL equal the output of evaluating every rule

#### Scenario: An operator edits a bundled rule
- **WHEN** the active rule's digest differs from the bundled one
- **THEN** the writer SHALL evaluate it with the rule engine

### Requirement: Records are stored as received
The writer SHALL NOT redact, mask or rewrite record content on the write path. Removing content before storage SHALL be done only by a rule an operator configures.

#### Scenario: A log line holds a credential-shaped string
- **GIVEN** a synthetic log whose body is `login failed password=example-not-a-secret`
- **WHEN** the writer stores it
- **THEN** the stored body SHALL equal the received body

### Requirement: Control-plane state is applied by core from state inputs
The writer SHALL NOT write a table that an Ash resource owns, and SHALL NOT write Dgraph. For such state it SHALL publish a typed, validated state input with an idempotency key to a work-queue stream that refuses publishes when full. `serviceradar-core` SHALL apply each state input idempotently, and where a family requires one writer per key it SHALL be applied by the replica that holds the fenced lease on that key's block.

#### Scenario: A Kubernetes node snapshot arrives
- **WHEN** the writer receives a valid node snapshot
- **THEN** it SHALL publish a state input for it and SHALL NOT write `k8s_nodes_current`
- **AND** core SHALL apply the snapshot through its resource

#### Scenario: A state input is delivered twice
- **WHEN** core receives the same state input a second time
- **THEN** the state SHALL be unchanged by the second delivery

#### Scenario: A promotion alert without a stateful rule
- **GIVEN** a promotion rule whose alert setting is on and no stateful rule that matches the promoted event
- **WHEN** a log of High severity matches the promotion rule
- **THEN** the writer SHALL store the promoted `events` row and publish a promotion-alert state input
- **AND** core SHALL create exactly one `Alert` for it
- **AND** a redelivery of the same log SHALL NOT create a second `Alert`

#### Scenario: Core's owners are stopped
- **GIVEN** the state input stream is full because no owner is consuming
- **WHEN** state-bearing records keep arriving
- **THEN** their source streams SHALL lag and no record SHALL be lost

### Requirement: Edge records keep their delivery contract
An edge record SHALL NOT be ended with a terminal acknowledgement. A record that is refused or cannot be processed SHALL be copied to the edge-record dead-letter stream with its original bytes and headers, and its source SHALL be acknowledged only after that copy has a publish acknowledgement. The delivery slot and event ledger SHALL remain in CNPG, written by core. A bulk telemetry contract SHALL be stored by the writer in the same pass that decodes it, without being republished to another subject.

#### Scenario: A metrics batch record
- **WHEN** a valid `metrics.batch` edge record arrives
- **THEN** the writer SHALL store its points without republishing them
- **AND** core SHALL record its slot and ledger entry from the state input

#### Scenario: A record fails its scope check
- **WHEN** an edge record's slot scope does not match the record
- **THEN** it SHALL be in the edge-record dead-letter stream with its original bytes and headers
- **AND** no row SHALL be stored for it

### Requirement: Writer settings live in CNPG
Writer tuning (flush rows, bytes and age, load concurrency bounds, in-flight budget, bucket counts) SHALL be CNPG runtime settings with code defaults, published by core and applied by running replicas without a restart. Helm values SHALL carry only what Kubernetes needs to run the Deployment.

#### Scenario: An operator changes the flush age
- **WHEN** the setting is changed
- **THEN** every running replica SHALL apply it without restarting

#### Scenario: A fresh install
- **WHEN** no setting has been written
- **THEN** the writer SHALL run on its code defaults

### Requirement: A small install stays small
A single writer replica on default settings SHALL stay within the idle memory and CPU bounds stated in the capacity documentation, and a per-pull-request gate SHALL fail when it does not.

#### Scenario: Idle install
- **GIVEN** one replica with no traffic for 30 minutes
- **WHEN** the footprint gate measures it
- **THEN** the gate SHALL fail if memory or CPU exceeds its bound

### Requirement: Writer health covers every replica
Cluster health SHALL list every writer replica with its readiness, snapshot versions and consumer lag, and SHALL report ingestion unhealthy when no replica is ready or when a stream has no consumer. Writer health and metrics SHALL be published through JetStream.

#### Scenario: No replica is ready
- **WHEN** every writer replica reports not ready
- **THEN** cluster health SHALL report ingestion unhealthy with each replica's reason

### Requirement: The ingestion target is proven by gates that can fail
ServiceRadar SHALL validate a sustained 2,000,000 stored records per second, counted in records, on a documented reference topology with a synthetic load gate before every release cut. The gate SHALL count records by synthetic id and SHALL fail on any lost or duplicated record, on consumer lag that does not return to zero, and on a time-to-queryable above its bound. Per-pull-request gates SHALL fail when a transform's measured cost exceeds its floor.

#### Scenario: A record is lost at scale
- **GIVEN** the fleet-scale gate at 2,000,000 records per second for one hour
- **WHEN** one synthetic id is missing from the store at the end
- **THEN** the gate SHALL fail and name the dataset

#### Scenario: A transform regresses
- **WHEN** a pull request lowers a dataset's records per core-second below its floor
- **THEN** the transform gate SHALL fail

### Requirement: Kubernetes collectors use binary JetStream payloads

The direct Kubernetes inventory publisher SHALL send versioned protobuf
snapshots on `inventory.k8s.nodes` and `inventory.k8s.public_endpoints`.
The Rust writer SHALL validate their family, cluster, timestamp and record
count before publishing the snapshot bytes for the Core owner. Trivy reports
SHALL use OTLP KeyValueList. A malformed or JSON collector message SHALL be
rejected without emitting a state update or a database row. The existing edge
grant and cluster checks SHALL still apply to agent-forwarded snapshots.

#### Scenario: A full snapshot changes

- **WHEN** an endpoint or Node snapshot changes
- **THEN** the collector publishes its encoded snapshot through JetStream
- **AND** Core receives the cluster, timestamp and records including endpoint targets and hints
- **AND** a valid empty snapshot reaches Core as an empty set

#### Scenario: Invalid data cannot clear a cluster

- **WHEN** a publisher sends JSON, a truncated frame or a snapshot for a different family
- **THEN** the writer rejects it before dispatch
- **AND** no empty replacement snapshot is emitted

#### Scenario: A report is redelivered

- **WHEN** the same report is received twice
- **THEN** both copies produce the same report and observation identities
- **AND** Core retains ownership of promotion and digest advancement

### Requirement: Behavior parity is proven before the switch
Before the Elixir processors are deleted, every writer transform SHALL produce output equal to theirs, field for field and id for id, on a committed oracle of invented fixtures, except for differences the oracle lists with a reason. The Elixir processors SHALL be tested against the same oracle until they are deleted, so that a change to their behavior fails the writer's parity gate until the writer follows it.

#### Scenario: A field is mapped differently
- **WHEN** a writer transform produces a row that differs from the oracle in one unlisted field
- **THEN** the parity gate SHALL fail and name the field

#### Scenario: An Elixir processor is fixed before the switch
- **WHEN** a pull request changes what an Elixir processor produces for an oracle fixture
- **THEN** the Elixir oracle test SHALL fail until the expected output is updated
- **AND** the writer's parity gate SHALL then fail until the transform matches

### Requirement: The switch is one release and loses nothing
The release that introduces the writer SHALL remove the Elixir EventWriter pipelines and processors. Durable names, filter subjects and acknowledgement cursors SHALL be unchanged wherever the stream layout is unchanged. The writer SHALL NOT consume an ordered or alert-feeding stream until the alert-evaluation cutover marker exists.

#### Scenario: Old and new run together during the rollout
- **GIVEN** a rolling deploy in which a pre-switch core replica and a writer replica pull from one shared durable
- **WHEN** synthetic records with ids are published
- **THEN** every record SHALL be stored exactly once

#### Scenario: An alert-feeding stream before the marker
- **WHEN** the writer starts and the cutover marker does not exist
- **THEN** it SHALL NOT consume alert-feeding streams
- **AND** those streams SHALL retain their messages
