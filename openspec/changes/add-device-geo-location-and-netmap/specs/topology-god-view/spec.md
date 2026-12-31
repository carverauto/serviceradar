## ADDED Requirements

### Requirement: Historical Topology and Link Utilization Replay API
The system SHALL record bounded periodic snapshots of canonical topology edges paired with directional link utilization, speed, and error/discard rates, and SHALL expose an authenticated replay API (`GET /api/v1/topology/replay`) for time-range scrubbing.
Snapshots MUST respect configured telemetry retention bounds and MUST NOT degrade live God View snapshot publication latency.

#### Scenario: Operator scrubs backbone topology to a past window
- **GIVEN** periodic topology utilization snapshots recorded over the last 24 hours
- **WHEN** an operator requests `GET /api/v1/topology/replay?start=...&end=...`
- **THEN** the API returns ordered timestamped frames containing node health summaries and directional link throughput, utilization percentage, and error/discard rates
