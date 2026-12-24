## ADDED Requirements

### Requirement: Long-lived camera media stream
The agent SHALL send the media of one camera stream profile over one bidirectional stream that stays open for the life of the relay and carries open, media, acknowledgement, lease renewal and close.

#### Scenario: Relay runs for a long time
- **GIVEN** an admitted relay on an agent and a gateway that both support the long-lived stream
- **WHEN** the relay has carried more bytes than the gateway's limit for a single request body
- **THEN** the stream SHALL still be open
- **AND** each frame SHALL have been forwarded when it arrived, without waiting for the end of the stream

#### Scenario: Stream opens on any gateway
- **GIVEN** an agent whose control connection is on gateway `A`
- **WHEN** the agent opens a media stream that reaches gateway `B`
- **THEN** gateway `B` SHALL accept it if the agent identity, lease token, camera and profile match the relay
- **AND** SHALL NOT need session state from gateway `A`

#### Scenario: Acknowledged is not stored
- **WHEN** an acknowledgement reports a sequence number
- **THEN** it SHALL mean that core or the assigned recorder accepted the media up to that number
- **AND** the system SHALL NOT report the media as recorded because of the acknowledgement

### Requirement: Media streams are bound to the agent identity
The gateway SHALL verify the client certificate when a media stream opens, bind the stream to that agent, and end the stream when the certificate expires or is revoked on that gateway.

#### Scenario: Certificate is revoked during a stream
- **GIVEN** an open media stream of agent `A`
- **WHEN** the certificate of agent `A` is revoked on the gateway that carries the stream
- **THEN** the gateway SHALL end the stream within two seconds

#### Scenario: Stream names another agent's relay
- **WHEN** agent `B` opens a media stream for a relay that belongs to agent `A`
- **THEN** the gateway SHALL refuse it
- **AND** the relay of agent `A` SHALL continue

### Requirement: Camera media does not share the control connection
An agent SHALL carry long-lived camera media streams on a bounded pool of connections separate from its control connection, and SHALL open another connection before the stream limit of a connection is reached.

#### Scenario: More cameras than streams per connection
- **GIVEN** a gateway that allows 100 streams per connection
- **WHEN** an agent with enough capacity relays 250 cameras
- **THEN** all 250 SHALL stream at the same time

#### Scenario: Media connection fails
- **WHEN** one media connection is lost
- **THEN** the control stream and the cameras on other connections SHALL continue
- **AND** the affected cameras SHALL reopen on another connection

### Requirement: Backpressure and explicit media loss
The system SHALL bound the media it buffers for each camera and in total, and SHALL report every frame it drops from a recorded stream so that the recording shows a gap.

#### Scenario: One receiver is slow
- **WHEN** core or a recorder stops accepting media for one camera
- **THEN** that camera's sender SHALL be slowed
- **AND** other cameras SHALL continue
- **AND** buffered media SHALL stay within its bounds

#### Scenario: Uplink is too slow for all cameras
- **GIVEN** an agent with recorded cameras and cameras that are only viewed
- **WHEN** the uplink cannot carry all of them
- **THEN** the agent SHALL stop viewer-only streams before it drops media of recorded streams
- **AND** each stopped stream SHALL show the reason

#### Scenario: Recorded media is dropped
- **WHEN** the agent has to drop frames of a recorded stream, or loses them between the camera and itself
- **THEN** it SHALL continue at a keyframe
- **AND** the recording SHALL contain a gap that covers the missing interval
- **AND** the interval SHALL NOT be shown as recorded

### Requirement: Camera admission by capacity
Agents, gateways and core replicas SHALL admit camera streams by reserved bandwidth, CPU and memory, with a count only as a safety ceiling, and SHALL refuse before a relay is opened further along the path.

#### Scenario: Capacity is available
- **GIVEN** an agent, a gateway and a core replica within their budgets
- **WHEN** a camera is opened for viewing or for recording
- **THEN** it SHALL be admitted regardless of how many cameras they already carry, up to the safety ceiling

#### Scenario: No room
- **WHEN** a stream would exceed a budget
- **THEN** the system SHALL refuse it with a reason that names the component and the resource
- **AND** the camera page and the API SHALL show that reason with current use and budget
- **AND** running streams SHALL NOT be ended because of it

#### Scenario: Settings without a deployment change
- **GIVEN** an installation whose operator cannot change deployment values
- **WHEN** the operator changes a capacity setting in the product
- **THEN** agents and gateways SHALL apply it to new streams without a restart
- **AND** an installation without any such setting SHALL run on defaults taken from qualification

### Requirement: No shared per-frame work on the media path
The gateway and core SHALL handle each frame only in processes that belong to that camera's relay.

#### Scenario: One camera stalls
- **GIVEN** many cameras on one gateway
- **WHEN** handling of one camera's frame is delayed
- **THEN** frames of other cameras SHALL NOT wait for it

### Requirement: Relays spread over core replicas
A gateway SHALL place a new relay on a core replica that has free capacity and SHALL prefer the one with the most.

#### Scenario: Several core replicas
- **GIVEN** three core replicas with equal capacity and no relays
- **WHEN** a gateway opens 90 relays of equal bitrate
- **THEN** each replica SHALL carry some of them
- **AND** none SHALL be refused while another replica has room

### Requirement: Camera agent groups
The system SHALL let an operator group agents that reach the same cameras, assign each camera of the group to one of them by free capacity, and keep that assignment until a stated reason to move it.

#### Scenario: Cameras are spread
- **GIVEN** a group of two agents with room
- **WHEN** cameras without an agent are assigned
- **THEN** each SHALL get exactly one agent, the one with more free bandwidth
- **AND** cameras that already have an agent SHALL stay

#### Scenario: Agent is lost
- **GIVEN** a camera of a group whose agent no longer responds
- **WHEN** the agent's own stop deadline and the safety margin have passed, and automatic moves are qualified and enabled
- **THEN** the camera SHALL move to another agent of the group with a higher epoch
- **AND** media with the older epoch SHALL be refused
- **AND** a recorded camera SHALL show the interval as a gap

#### Scenario: Camera records locally while disconnected
- **GIVEN** a camera that records locally under an offline grant
- **WHEN** its agent is not reachable from the platform
- **THEN** the system SHALL NOT move it automatically

### Requirement: Mixed versions of the media transport
Agents and gateways of adjacent releases SHALL relay cameras in every combination during a rollout and after a rollback.

#### Scenario: New agent, old gateway
- **WHEN** a gateway does not implement the long-lived stream
- **THEN** the agent SHALL use the batched upload on its control connection

#### Scenario: Old agent, new gateway
- **WHEN** an agent uses the batched upload
- **THEN** the gateway SHALL accept it under the same capacity admission

#### Scenario: Operator returns to the batched upload
- **WHEN** an operator sets the transport to batched in the product
- **THEN** streams opened afterwards SHALL use it without a new deployment

### Requirement: Camera transport capacity is qualified
The system SHALL state a supported number of cameras per agent or gateway only after a synthetic load test at that number has met the declared limits, and SHALL mark every other figure as a target.

#### Scenario: A step fails
- **WHEN** a step of the ladder misses a limit or was not run
- **THEN** that number SHALL NOT be published as supported
- **AND** the default safety ceiling SHALL stay at the highest step that passed
