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

### Requirement: Capacity is measured, not assumed
The repository SHALL keep the media capacity benchmark and a published table of measured viewers, packets per second and bitrate per CPU core for the relay and for the media server.
Sizing documentation SHALL mark every figure that was not measured as an estimate.

#### Scenario: Relay implementation changes
- **WHEN** the TURN server image, its receive settings or its implementation changes
- **THEN** the benchmark SHALL be run again and the published table updated before the change becomes the chart default
