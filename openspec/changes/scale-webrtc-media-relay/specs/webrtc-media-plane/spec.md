## ADDED Requirements

### Requirement: Bounded media ports
Every WebRTC peer that serves media SHALL bind its host candidates inside a configured UDP port range.
When no port in the range is free, the system SHALL refuse the viewer with a capacity error that lets the player use websocket playback, and SHALL count the refusal.

#### Scenario: Viewer uses a port in the range
- **GIVEN** a media port range is configured
- **WHEN** a WebRTC viewer session is created
- **THEN** each host candidate offered to the browser SHALL use a port inside that range

#### Scenario: Range is exhausted
- **GIVEN** every port in the range is in use on a media pod
- **WHEN** another viewer asks for WebRTC on that pod
- **THEN** the request SHALL fail with a capacity error
- **AND** the viewer SHALL remain eligible for websocket playback

### Requirement: Direct viewer path
The system SHALL let a browser receive media straight from the media pod when the deployment publishes a public address for it, and SHALL use the TURN relay only when no direct pair succeeds.
The media pod SHALL advertise the public address it is reachable at; private pod addresses SHALL NOT be sent to browsers outside the cluster when a public address is configured.
The direct path SHALL be off by default.

#### Scenario: Viewer on an ordinary network
- **GIVEN** a media pod with a published public address and open media ports
- **WHEN** a browser that can send UDP to the internet starts a viewer
- **THEN** the selected candidate pair SHALL NOT use a relay candidate

#### Scenario: Viewer on a restrictive network
- **GIVEN** the direct path is enabled
- **AND** a browser whose network blocks UDP to the media ports
- **WHEN** the viewer negotiates
- **THEN** ICE SHALL complete over the relay without operator action

#### Scenario: Public address is wrong
- **GIVEN** a configured public address that does not reach the media pod
- **WHEN** viewers negotiate
- **THEN** they SHALL connect through the relay
- **AND** the share of direct connections SHALL be visible as a metric so the operator can see the fault

### Requirement: Media capacity scales apart from the control plane
The system SHALL support running camera relay pipelines and their WebRTC viewers in a media pool whose replicas, CPU, memory and rollout are independent of core-elx.
A deployment without a media pool SHALL keep serving media from core-elx with the same behavior.
Media pods SHALL NOT run migrations, Oban queues or EventWriter consumers.

#### Scenario: Core rolls while viewers watch
- **GIVEN** viewers connected to a media pool
- **WHEN** core-elx is rolled out
- **THEN** established WebRTC media SHALL continue without a reconnect

#### Scenario: Small installation
- **GIVEN** no media pool is configured
- **WHEN** an operator opens a camera
- **THEN** core-elx SHALL serve the relay and its viewers

### Requirement: One camera serves viewers on several media pods
The system SHALL let viewers of one camera profile be served by several media pods while the camera keeps one source session and one uplink.
Additional pods SHALL subscribe to the pod that owns the ingest and SHALL receive one copy of the encoded stream each, regardless of their viewer count.
Subscriptions SHALL have bounded queues, and a slow subscriber SHALL NOT delay the owner or other subscribers.
The stream SHALL NOT travel over Erlang distribution.

#### Scenario: Popular camera exceeds one pod
- **GIVEN** a camera whose viewers fill the media pod that owns its ingest
- **WHEN** another viewer opens that camera
- **THEN** the viewer SHALL be placed on a second pod that subscribes to the owner
- **AND** the agent SHALL NOT be asked for a second upload

#### Scenario: Owner pod is lost
- **GIVEN** a camera served through an owner and one subscriber pod
- **WHEN** the owner pod disappears
- **THEN** one new owner SHALL be selected and the agent uplink re-established once
- **AND** the subscriber's viewers SHALL resume after the same authorization checks as a new viewer

### Requirement: Viewer admission by media capacity
Each media pod SHALL report its rated and current viewers, egress bitrate and free media ports, and new viewers SHALL be placed on a pod with room.
When no pod has room, the system SHALL refuse the WebRTC viewer with a capacity error instead of degrading viewers already connected.

#### Scenario: All media pods are full
- **GIVEN** every media pod is at its rated capacity
- **WHEN** a user opens another camera
- **THEN** the request SHALL be refused with a capacity error the player shows
- **AND** existing viewers SHALL keep their loss and latency

### Requirement: Capacity is measured, not assumed
The repository SHALL keep the media capacity benchmark and a published table of measured viewers, packets per second and bitrate per CPU core for the relay and for the media server.
Sizing documentation SHALL mark every figure that was not measured as an estimate.

#### Scenario: Relay implementation changes
- **WHEN** the TURN server image, its receive settings or its implementation changes
- **THEN** the benchmark SHALL be run again and the published table updated before the change becomes the chart default
