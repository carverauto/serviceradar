## ADDED Requirements

### Requirement: Camera sources carry a lifecycle
The system SHALL record a lifecycle for every camera source: active, missing (the vendor stopped reporting it) or retired (with a reason of `device_deleted`, `vendor_removed` or `operator_removed`, the time, and the actor).
Every lifecycle transition MUST append a row to an append-only lifecycle event log carrying the previous state, the new state, the reason and the actor. The log SHALL NOT be updatable or deletable by application roles, and no write path SHALL be able to skip it.

#### Scenario: Retire is recorded
- **WHEN** a camera source is retired for any reason
- **THEN** the source records the retire time, reason and actor
- **AND** one lifecycle event row records the transition

#### Scenario: Reactivation leaves a trace
- **GIVEN** a retired camera source
- **WHEN** it is reactivated
- **THEN** the retire fields are cleared on the source
- **AND** the lifecycle event log still holds the earlier retire and now also the reactivation

### Requirement: Device deletion retires the device's camera sources
The system SHALL retire every camera source of a device that is not already retired as `operator_removed`, with reason `device_deleted`, in the same transaction that soft-deletes the device, including bulk deletion. A source already retired as `operator_removed` SHALL keep that reason.
Retiring SHALL close the source's open relay sessions and stop its scheduled and continuous recording. Recorded video SHALL be kept until its retention ends.
Restoring the device through the operator restore action SHALL reactivate only sources retired with reason `device_deleted`. Gateway or sweep driven restores of the device SHALL NOT reactivate camera sources.

#### Scenario: Deleting a camera's device
- **GIVEN** a camera source whose device an operator deletes
- **WHEN** the deletion commits
- **THEN** the source is retired with reason `device_deleted`
- **AND** its relay sessions are closed and it is no longer recorded
- **AND** its existing recordings remain stored

#### Scenario: Existing tombstones are backfilled
- **GIVEN** camera sources whose device was soft-deleted before this change
- **WHEN** the migration runs
- **THEN** those sources are retired with reason `device_deleted` and a lifecycle event each

#### Scenario: Operator restores the device
- **GIVEN** a device restored by an operator
- **WHEN** the restore commits
- **THEN** its sources retired as `device_deleted` become active again

#### Scenario: Operator removal survives device delete and restore
- **GIVEN** a camera an operator removed, retired as `operator_removed`
- **WHEN** its device is deleted and later restored by an operator
- **THEN** the camera stays retired as `operator_removed` throughout

### Requirement: Vendor snapshots retire cameras the vendor no longer reports
The system SHALL mark an active camera source missing when a discovery payload that its plugin declares complete for the assignment omits a source previously reported by that assignment, and SHALL retire it with reason `vendor_removed` once it has been missing longer than a grace window (default 24 hours, configurable in camera settings).
A payload not declared complete MUST NOT mark any source missing. Snapshot omission MUST NOT change a source already retired as `device_deleted` or `operator_removed`. A missing source reported again SHALL become active. A source retired as `vendor_removed` and reported again SHALL be reactivated, with a lifecycle event.

#### Scenario: Camera removed from the NVR
- **GIVEN** a camera reported by a UniFi Protect assignment
- **WHEN** complete snapshots omit it for longer than the grace window
- **THEN** it is first marked missing and then retired as `vendor_removed`
- **AND** it no longer reports as available

#### Scenario: Partial payload
- **WHEN** a payload not declared complete omits a known camera
- **THEN** the camera's lifecycle does not change

#### Scenario: Omission does not override an operator removal
- **GIVEN** a camera retired as `operator_removed`
- **WHEN** complete snapshots omit it for longer than the grace window and then report it again
- **THEN** it stays retired as `operator_removed`

#### Scenario: Camera returns within the grace window
- **GIVEN** a camera marked missing
- **WHEN** a later complete snapshot reports it
- **THEN** it is active again and was never retired

### Requirement: Camera ingest never revives an operator's deletion
The camera ingestor SHALL keep a source retired with reason `device_deleted` or `operator_removed` when its vendor still reports it, updating only observation fields so the UI can show that the vendor still reports a removed camera.
The ingestor MUST NOT fail on a camera whose device is soft-deleted, and a descriptor that fails SHALL be reported for that camera without preventing the rest of the payload from being ingested.

#### Scenario: Vendor still reports a deleted camera
- **GIVEN** an operator deleted a camera's device in ServiceRadar but not in the NVR
- **WHEN** the next discovery payload reports the camera
- **THEN** the source stays retired and its device stays deleted
- **AND** the removed-cameras list shows it as still reported by the vendor

#### Scenario: One bad descriptor
- **WHEN** one camera descriptor in a payload fails to ingest
- **THEN** the other cameras in the payload are ingested
- **AND** the failure names the camera

### Requirement: Camera readers exclude retired sources by default
Every camera surface (first-party walls, the camera browser, the dashboard card, pickers, counts, SRQL `in:cameras`, dashboard package camera APIs and relay open) SHALL apply one default rule: exclude retired camera sources unless the caller explicitly asks for them (`include_retired:true` in SRQL, the removed-cameras list in the UI), and include missing sources with a visible missing state that SHALL NOT count as available.
Relay open for a retired source MUST be refused with a distinguishable `camera_retired` error.

#### Scenario: Deleted camera leaves the dashboard
- **GIVEN** a camera whose device was deleted
- **WHEN** a user opens `/dashboard`, `/cameras` or a camera wall
- **THEN** the camera is not shown and is not counted

#### Scenario: Missing camera stays visible
- **GIVEN** a camera marked missing and inside the grace window
- **WHEN** a wall, the dashboard card or a dashboard package lists cameras
- **THEN** the camera is listed with its missing state
- **AND** it is not counted as available

#### Scenario: Stale link to a deleted camera's live view
- **WHEN** a user opens the live view of a retired camera from an old link
- **THEN** no relay session is opened
- **AND** the page states that the camera was removed and links to its retained recordings

#### Scenario: SRQL opt-in
- **WHEN** a user queries `in:cameras include_retired:true`
- **THEN** retired sources are returned with their lifecycle fields

### Requirement: Recordings of a removed camera stay reachable
The system SHALL keep the recordings of a retired camera viewable by users with recording view permission until retention removes them, and SHALL label the camera "Removed" with the retire time and reason wherever those recordings are shown.
A retired camera source SHALL NOT be deleted, including after its last recording expires, so its retained identity keeps ingest from recreating the camera.

#### Scenario: Investigating footage after removal
- **GIVEN** a retired camera with recordings inside retention
- **WHEN** an authorized user opens its recordings
- **THEN** the timeline plays the retained footage
- **AND** the page labels the camera as removed

#### Scenario: Last footage expires
- **GIVEN** a camera retired as `operator_removed` that its vendor still reports
- **WHEN** retention removes its last recording and the next discovery payload reports it
- **THEN** the camera source still exists and stays retired

### Requirement: Operators can remove a camera directly
The camera UI SHALL let a user with device delete permission remove a camera, retiring its source with reason `operator_removed` without deleting the device, and SHALL list removed cameras with a restore action. Restoring a camera whose device is deleted SHALL be refused.

#### Scenario: Remove a camera that an NVR still exposes
- **WHEN** an operator removes a camera from `/cameras`
- **THEN** the camera disappears from every live view
- **AND** its device remains in inventory
- **AND** the removed-cameras list offers to restore it
