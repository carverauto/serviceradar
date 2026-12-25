## ADDED Requirements

### Requirement: Deleted Device Sightings Entity
SRQL SHALL provide `in:deleted_device_sightings` with filters for device, address, observer kind, observer reference, acknowledgement and last-seen time, under the same read permission as devices.

#### Scenario: List what one sweep job still finds
- **WHEN** a user runs `in:deleted_device_sightings observer_kind:sweep acknowledged:false sort:last_seen_at:desc`
- **THEN** the result SHALL list the unacknowledged sightings made by sweeps, most recent first
