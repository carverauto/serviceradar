## ADDED Requirements
### Requirement: Arancini-backed BMP Collector Runtime
The BMP ingestion runtime SHALL use an Arancini-based collector implementation and deliver typed binary records through JetStream.

#### Scenario: Collector uses external Arancini dependency
- **GIVEN** ServiceRadar builds the BMP collector
- **WHEN** the collector dependency graph is resolved
- **THEN** it SHALL consume `arancini-lib` as an external dependency
- **AND** it SHALL NOT require the `arancini` repository to be vendored into the ServiceRadar monorepo

#### Scenario: Only the Rust telemetry writer receives BMP telemetry
- **WHEN** the collector publishes a decoded record
- **THEN** it SHALL publish to `ARANCINI_CAUSAL`
- **AND** the Rust writer SHALL reject a payload that does not match the subject's binary schema before emitting a row or state input
- **AND** Core SHALL NOT subscribe a JSON processor to BMP traffic

### Requirement: BMP Publish Contract Stability
The BMP collector SHALL maintain stable subject and event mappings for replay.

#### Scenario: Route updates and withdrawals
- **WHEN** a route is announced or withdrawn
- **THEN** the collector SHALL publish an unpacked Cap'n Proto `Update` on `arancini.updates.>`
- **AND** preserve the peer, routing family, prefix, timestamp, presence of optional attributes and withdrawal flags
- **AND** the writer SHALL derive the route direction from that update

#### Scenario: Peer and router lifecycle
- **WHEN** the router connection changes or a peer changes state
- **THEN** the collector SHALL publish a protobuf `BmpRouterEvent` on `arancini.routers.>` or `BmpPeerEvent` on `arancini.peers.>` respectively
- **AND** the Rust writer SHALL forward the typed transition and stream sequence to the corresponding Core state owner

#### Scenario: Add-Path decoding
- **WHEN** a route arrives for a peer after Peer Up
- **THEN** the collector SHALL decode path identifiers only for negotiated address families in that direction
- **AND** distinguish path ID zero from an absent ID, even when both encodings could parse
- **AND** clear negotiation for that peer on Peer Down and for the session on disconnect

#### Scenario: Combined update validation
- **WHEN** an update contains classic or multiprotocol announcements and withdrawals
- **THEN** the collector SHALL reject malformed or oversized input before dispatching any route
- **AND** an announcement SHALL supersede a simultaneous withdrawal for the same peer, family, prefix and path ID
- **AND** withdrawals of other known routes SHALL retain their own identities

### Requirement: BMP Ingest Backpressure and Ack Safety
The BMP collector SHALL apply bounded backpressure and publish-ack handling so burst ingress does not silently drop events.

#### Scenario: Burst ingest triggers bounded buffering
- **GIVEN** BMP event volume exceeds immediate publish throughput
- **WHEN** the collector's publish queue grows
- **THEN** the collector SHALL apply bounded buffering/backpressure controls
- **AND** it SHALL emit telemetry for queue depth and publish outcomes

#### Scenario: Publish ack timeout is handled explicitly
- **GIVEN** JetStream acknowledgements exceed configured timeout
- **WHEN** a publish ack timeout occurs
- **THEN** the collector SHALL surface an explicit error/metric
- **AND** it SHALL avoid reporting the timed-out publish as a successful delivery
