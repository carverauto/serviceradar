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
- **THEN** a `block.archive_verified` message carries the entry ID, the block's seal time as `sealed_at`, and the digest of the matching receipt, if present

### Requirement: Core-owned recording events stream
Core SHALL create and reconcile `CAMERA_RECORDING_EVENTS` (subjects `camera.recording.>`, file storage, configurable `max_age` as specified by `add-recording-event-replay`, finite `max_bytes` from chart values, metadata `serviceradar.owner` `core-elx`) when recording events are enabled, independently of EventWriter. The render-time JetStream budget MUST count the stream until it is explicitly decommissioned.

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

### Requirement: Receipt status for authorized recordings
When enabled, web-ng SHALL use a bounded provider lookup for the viewer's catalog. Each reply SHALL echo the configured profile and the request digest. The full "Secured by Integrity" badge SHALL require the production profile and a matching receipt for every block in a nonempty selection. The camera switcher SHALL scope other cameras to the latest available block. A receipt SHALL NOT imply continuous capture, trusted wall time, current media verification or successful retention.

#### Scenario: Test receipts are distinct from production coverage
- **WHEN** a viewer configured for test receives matching test receipts
- **THEN** the switcher, timeline, holds and catalog SHALL label them as test receipts without a secured badge

#### Scenario: Missing or mismatched reply binding
- **WHEN** any batch reply omits or mismatches the configured profile or request digest
- **THEN** the entire lookup SHALL be unavailable

#### Scenario: Latest available block in the camera switcher
- **WHEN** a newer block has no playable copy or has zero duration
- **THEN** the switcher checks the newest non-quarantined block with a recording ID, positive duration and a present local copy or verified archive
- **AND** an invalid identity, invalid descriptor or missing receipt for that block leaves the badge absent even if an older block has a receipt

#### Scenario: Gaps or partial receipts
- **WHEN** a time range includes gaps or blocks without a confirmed receipt
- **THEN** the rail excludes gaps and unconfirmed intervals and the holds drawer identifies only matching blocks
- **AND** a partially covered selection shows the covered count without the full badge

#### Scenario: Disabled, unavailable or stale
- **WHEN** the feature is disabled, a provider fails or a response belongs to a previous camera or range
- **THEN** web-ng makes no positive claim from that response and playback and holds remain available

#### Scenario: Drawer in the application shell
- **WHEN** the viewer opens the catalog or detection zones drawer under fixed navigation
- **THEN** the title and close control remain visible above the navigation while the contents scroll independently

### Requirement: Public certificate inventory for recording consumers
With certificate authorization enabled, the chart SHALL accept an explicit
public leaf for an enabled recording reader or add-on consumer. Core SHALL
receive only the named public certificate alongside the existing inventory.
The capability declaration SHALL identify the configured projection separately
from the broker's actual adoption and connection status.

#### Scenario: The recording reader joins after Core starts
- **GIVEN** recording events are enabled and the chart lists the reader's public certificate
- **WHEN** Core starts before the dedicated client Secret exists
- **THEN** the missing optional leaf does not block startup
- **AND** when the leaf arrives, normal first-adoption rules apply to its exact subject and issuing CA

#### Scenario: A projection has no grant or names a private file
- **WHEN** the requested identity has no enabled route, names a different Secret, selects a private key or duplicates a projection
- **THEN** the chart rejects the configuration before installation
