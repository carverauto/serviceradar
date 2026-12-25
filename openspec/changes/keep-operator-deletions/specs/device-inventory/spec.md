## MODIFIED Requirements

### Requirement: Restore Soft-Deleted Devices
The system SHALL support restoring soft-deleted devices, and every restore, whatever path performs it, SHALL clear tombstone metadata, increment `identity_revision`, and leave a `device_revival_audit` row. A device soft-deleted because it was merged into another device SHALL NOT be restored by discovery.
A device soft-deleted with `deleted_reason` `source_retired` SHALL be restored only by the
corroborated return of its retired source identifier or by an operator, and a device
soft-deleted with `deleted_reason` `seed_released` only by an operator; no sweep, address-only
or MAC-only sighting SHALL restore either. A sweep SHALL restore a tombstone only
when the address it matched answered. It SHALL then restore a `stale_ephemeral` tombstone
whatever the device's discovery sources, and a tombstone with any other permitted reason only
when the device has a discovery source other than the sweep.
A device deleted by an operator, singly or in bulk, SHALL be restored only by an operator; no
sweep, discovery poll, integration sync, camera inventory or agent check-in SHALL restore it,
before or after its data is purged, and none of them SHALL create another device in its place.
A sync carrying the deleted device's own source identifier SHALL be withheld on the tombstone
and SHALL NOT be re-seeded onto a new uid. The return of a retired source identifier whose
last holder an operator deleted SHALL neither restore that device nor issue the identifier to
a new device. An agent identifier that names an operator-deleted device SHALL still match it
when no live device matches the check-in, so the check-in is refused; a live device SHALL NOT
be passed over for the tombstone. A source reporting a different source identifier behind the same
MAC SHALL get a device of its own.
When it purges an operator-deleted device, the system SHALL keep its name, hostname, address
and identifiers, SHALL NOT collect those identifiers by age, and SHALL keep its sightings and
their acknowledgements, and SHALL keep its agent and the agent's checks with the agent still
naming the tombstone. Every other deletion, its agents included, SHALL be purged as before. A tombstone purged
before this rule applied SHALL be recognized only by uid and address seed.
No sweep write SHALL change the availability or last-seen time of a tombstone that the sweep
does not restore.

#### Scenario: Restore clears tombstone metadata
- **GIVEN** a device with `deleted_at` set
- **WHEN** an admin or operator restores the device
- **THEN** `deleted_at` SHALL be cleared
- **AND** `deleted_by` and `deleted_reason` SHALL be cleared
- **AND** `identity_revision` SHALL be incremented
- **AND** the device SHALL appear in default inventory reads

#### Scenario: Discovery restores a deleted device
- **GIVEN** a device with `deleted_at` set, a `deleted_reason` that is not an operator deletion, `merged`, `source_retired` or `seed_released`, and a discovery source other than the sweep
- **WHEN** an integration sync or agent check-in matches the device identity, or a sweep that matches it finds its address answering
- **THEN** the device SHALL be restored automatically
- **AND** `identity_revision` SHALL be incremented
- **AND** availability/last_seen metadata SHALL be updated from the discovery result

#### Scenario: Discovery does not restore a merged-away device
- **GIVEN** a device soft-deleted with `deleted_reason` `merged`
- **WHEN** a sweep, integration sync, or agent check-in matches it
- **THEN** the match SHALL resolve to the device it was merged into
- **AND** the merged-away device SHALL remain deleted

#### Scenario: A sweep restores an expired sweep-only device
- **GIVEN** a device discovered only by sweeps was soft-deleted with `deleted_reason` `stale_ephemeral` while holding address `192.0.2.20`
- **AND** no live device holds `192.0.2.20`
- **WHEN** a sweep finds `192.0.2.20` answering
- **THEN** the device SHALL be restored
- **AND** `identity_revision` SHALL be incremented and a `device_revival_audit` row SHALL record the `stale_ephemeral` tombstone it cleared
- **AND** its availability and last-seen time SHALL be updated from the sweep result

#### Scenario: A sweep does not write to a tombstone it does not restore
- **GIVEN** a device discovered only by sweeps was soft-deleted by an operator while holding address `192.0.2.21`
- **AND** no live device holds `192.0.2.21`
- **WHEN** a sweep finds `192.0.2.21` answering
- **THEN** the device SHALL remain deleted
- **AND** its availability and last-seen time SHALL NOT change

#### Scenario: A sweep that finds the address down does not restore a deleted device
- **GIVEN** a device with a discovery source other than the sweep was soft-deleted by an operator while holding address `192.0.2.22`
- **AND** no live device holds `192.0.2.22`
- **WHEN** a sweep finds `192.0.2.22` not answering
- **THEN** the device SHALL remain deleted
- **AND** its availability and last-seen time SHALL NOT change

#### Scenario: Evidence does not restore a source-retired device
- **GIVEN** a device soft-deleted with `deleted_reason` `source_retired` after its Armis device id 1001 was retired
- **WHEN** a sweep, an address-only sighting or a sighting matching only its MAC `00:00:5e:00:53:01` arrives
- **THEN** the device SHALL remain deleted

#### Scenario: A returning source id restores a source-retired device
- **GIVEN** a device soft-deleted with `deleted_reason` `source_retired` after its Armis device id 1001 was retired
- **WHEN** Armis reports id 1001 again with the archived MAC and hostname
- **THEN** the device SHALL be restored and SHALL hold Armis device id 1001
- **AND** `identity_revision` SHALL be incremented and a `device_revival_audit` row SHALL be written

#### Scenario: A sweep does not restore an operator-deleted device that answers
- **GIVEN** a device with a discovery source other than the sweep was deleted by an operator while holding address `192.0.2.23`
- **AND** no live device holds `192.0.2.23`
- **WHEN** a sweep finds `192.0.2.23` answering
- **THEN** the device SHALL remain deleted
- **AND** the sweep SHALL NOT create another device for `192.0.2.23`

#### Scenario: An integration does not restore an operator-deleted device
- **GIVEN** a device was deleted by an operator
- **WHEN** its integration reports the same source identifier again
- **THEN** the device SHALL remain deleted
- **AND** no other device SHALL be created for that source identifier

#### Scenario: A returning retired source id does not reach an operator-deleted device
- **GIVEN** a device whose Armis device id 1002 was retired was then deleted by an operator
- **WHEN** Armis reports id 1002 again with the archived MAC and hostname
- **THEN** the device SHALL remain deleted
- **AND** no other device SHALL be created holding Armis device id 1002

#### Scenario: An agent check-in does not create a copy of an operator-deleted device
- **GIVEN** a device first created by an integration later gained an agent identifier and was then deleted by an operator
- **WHEN** that agent checks in
- **THEN** the device SHALL remain deleted
- **AND** no other device SHALL be created for the agent

#### Scenario: An operator deletion outlives retention
- **GIVEN** an operator-deleted device that held `192.0.2.24` was purged after the retention window
- **WHEN** a sweep finds `192.0.2.24` answering
- **THEN** no device SHALL be created or restored for that address

#### Scenario: An operator deletion keeps its identifiers through retention
- **GIVEN** an operator-deleted device that held an agent identifier was purged after the retention window
- **WHEN** that agent checks in
- **THEN** the check-in SHALL reach the tombstone and be refused
- **AND** no device SHALL be created for the agent
- **AND** the agent SHALL stay connected and listed, with its checks

## ADDED Requirements

### Requirement: Deleted Device Sightings
The system SHALL record a sighting when a sweep whose probe was answered, a discovery poll, an integration sync, a camera inventory run or an agent check-in reaches an operator-deleted device. A sighting SHALL hold the device, the observer, the address, the reported hostname and MAC when present, the first and last time seen, and a count. Repeated sightings by one observer SHALL update one record. Restoring the device SHALL remove its sightings. A failure to record a sighting MUST NOT fail the ingest that found it.

#### Scenario: A scheduled sweep keeps finding a deleted device
- **GIVEN** an operator-deleted device that held `192.0.2.23`
- **WHEN** the same sweep job finds `192.0.2.23` answering in three runs
- **THEN** one sighting SHALL name that sweep job with a count of 3 and the time of the last run

#### Scenario: An unanswered probe is not a sighting
- **GIVEN** an operator-deleted device that held `192.0.2.23`
- **WHEN** a sweep finds `192.0.2.23` not answering
- **THEN** no sighting SHALL be recorded

### Requirement: Deleted Devices Still Seen View
The Devices page SHALL show the number of operator-deleted devices with unacknowledged sightings and SHALL provide a view that lists them with who deleted them and when, the observers, and the last time seen. Users permitted to manage devices SHALL be able to restore the device, add a separate new device at the address, or keep the device deleted. Keeping it deleted SHALL record the operator and hide the sighting until a new observer sees the device or the reported hostname or MAC changes. Adding a new device SHALL give it a uid of its own, never the deleted device's uid, SHALL NOT restore the tombstone, and SHALL acknowledge the deleted device's current sightings as Keep deleted does. A deleted device's own page SHALL show its sightings, acknowledged ones included.

#### Scenario: Operator restores a device that is still there
- **GIVEN** a deleted device listed in the view
- **WHEN** an operator chooses Restore
- **THEN** the device SHALL return to inventory with its history that has not been purged
- **AND** it SHALL leave the view

#### Scenario: Another device now uses the address
- **GIVEN** a deleted device listed in the view, seen at `192.0.2.23`
- **WHEN** an operator chooses Add as new device
- **THEN** a separate device SHALL be created at `192.0.2.23` with a uid that is not the deleted device's uid
- **AND** the original device SHALL remain deleted
- **AND** the deleted device's current sightings SHALL be acknowledged, so it leaves the view and the count
- **AND** later sweeps of `192.0.2.23` SHALL update the new device

#### Scenario: A deleted device's page shows its sightings
- **GIVEN** a deleted device with one acknowledged and one unacknowledged sighting
- **WHEN** an operator opens the device's page
- **THEN** both sightings SHALL be listed

#### Scenario: Operator keeps the device deleted
- **GIVEN** a deleted device listed in the view because one sweep job sees it
- **WHEN** an operator chooses Keep deleted and the same sweep job sees it again with the same hostname and MAC
- **THEN** the device SHALL NOT return to the default view or the count
