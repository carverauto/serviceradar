## ADDED Requirements

### Requirement: Block lifecycle events
When recording capture is enabled, Core SHALL capture a `block.cataloged` event when a non-quarantined sealed block enters the catalog and a `block.archive_verified` event when its archive state becomes verified. Core MUST publish the events on `camera.recording.blocks.v1` with a stable message ID across publication retries. Each event MUST preserve the camera, stream, block and descriptor digest needed for correlation, follow the [recording block event contract](../../../../../docs/nvr-runtime.md#recording-block-events), and fit in 4 KiB of serialized JSON. Messages MUST exclude media content, credentials, bucket names, endpoints and object keys.

#### Scenario: Block cataloged
- **WHEN** a sealed block is cataloged
- **THEN** a `block.cataloged` message is stored in `CAMERA_RECORDING_EVENTS` whose `descriptor_sha256` equals the catalog row's value

#### Scenario: Catalog transaction rolls back
- **WHEN** the transaction that inserts a catalog row rolls back
- **THEN** no `block.cataloged` message is published for it

#### Scenario: Archive verified
- **WHEN** a catalog entry's `archive_state` becomes `verified`
- **THEN** a `block.archive_verified` message carries the entry ID and the digest of the matching receipt, if present

### Requirement: Core-owned recording events stream
Core SHALL create and reconcile `CAMERA_RECORDING_EVENTS` (subjects `camera.recording.>`, file storage, 7-day default `max_age`, finite `max_bytes` from chart values, metadata `serviceradar.owner` `core-elx`) when recording events are enabled, independently of EventWriter. The render-time JetStream budget MUST count the stream until it is explicitly decommissioned.

#### Scenario: Fresh install with recording enabled
- **WHEN** core starts with recording events enabled and the stream is absent
- **THEN** core creates it with a positive `max_bytes` and the owner metadata

### Requirement: Capability-gated provider evidence export
web-ng SHALL show an "Export evidence bundle" action on accepted holds only when a provider answers `integrity.rpc.evidence.capabilities.v1` with `evidence_bundle_export`, MUST authorize the user with the hold permission and camera scope, MUST record a `RecordingAccessAudit` row of kind `evidence_exported` before forwarding, and SHALL forward the request over `integrity.rpc.evidence.bundle.v1`.

#### Scenario: Provider absent
- **WHEN** no provider answers the evidence capabilities request
- **THEN** the hold view shows no export action

#### Scenario: Authorized export
- **WHEN** a permitted user exports an accepted hold and the provider is connected
- **THEN** an `evidence_exported` access-audit row exists and the user receives the provider's download link
