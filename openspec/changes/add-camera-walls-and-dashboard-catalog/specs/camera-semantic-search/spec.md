## MODIFIED Requirements

### Requirement: Pre-filtered authorized semantic clip search and access audit
The system SHALL require `devices.cameras.recordings.view`, held fleet-wide or through a device group grant, and resolve the caller's authorized `ServiceRadar.Camera.Source` scope and bounded time window in web-ng before forwarding a search to the Vantage provider over `vantage.rpc.semantic_search.v1`, SHALL forward only authorized `camera_source_id` values, and SHALL record an append-only `RecordingAccessAudit` (`event_kind: :semantic_search`) for every executed search.

#### Scenario: Scoped operator searches across authorized cameras
- **WHEN** an authenticated user with `devices.cameras.recordings.view`, fleet-wide or on a device group, submits a semantic query over a bounded time window
- **THEN** web-ng SHALL resolve the caller's authorized camera `Source` IDs first, send only those IDs to the Vantage provider, return the bounded hits with capture-time labels, explicit `time_basis` (`received` or `camera_reported`), and seekable timeline intervals, and append a `RecordingAccessAudit` row with `event_kind = :semantic_search`

#### Scenario: Live-only viewer without recording playback permission is denied
- **WHEN** a user who holds live camera viewing permission but holds `devices.cameras.recordings.view` neither fleet-wide nor on any device group requests `/api/cameras/search` or submits a LiveView semantic clip search
- **THEN** the system SHALL reject the request with `403 Forbidden` before calling the Vantage provider

#### Scenario: Requested camera outside caller scope is excluded before the provider call
- **WHEN** an operator filters semantic clip search by a `camera_source_id` outside their authorized `Source` scope
- **THEN** web-ng SHALL deny the request before calling the Vantage provider and SHALL leak zero scores, timestamps, or bounding boxes from unauthorized cameras

#### Scenario: Search fails closed without the Vantage provider
- **WHEN** `SERVICERADAR_VANTAGE_RPC_ENABLED` is not `true`, or the provider does not answer
- **THEN** `/api/cameras/search` SHALL return `503` and the LiveView surfaces SHALL report search as unavailable, without any in-process fallback
