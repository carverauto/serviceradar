## ADDED Requirements

### Requirement: Evidence for device SNMP readings
ServiceRadar SHALL let authorized operators review scalar and table candidates for one canonical device from built-in, plugin and user-defined templates without requiring an interface or an installed agent on that device.

#### Scenario: Candidate without discovery evidence
- **GIVEN** a catalog match and no recent reading
- **WHEN** an operator opens the catalog for the device
- **THEN** the match is a suggestion with unknown support and its source is visible
- **AND** no new poll starts and a valid custom OID remains selectable

#### Scenario: Bounded support check
- **WHEN** an authorized operator requests a support check for selected instances and columns
- **THEN** the assigned agent uses resolved credentials and bounded GETs and column walks
- **AND** the result records observation time, scope, supported values, explicit unsupported responses, access errors, timeouts and truncation separately
- **AND** a partial result cannot remove prior readings, enable polling or mark a device down

#### Scenario: Unauthorized check
- **WHEN** the caller lacks diagnostic permission or the assigned agent lacks an applicable credential
- **THEN** no request is dispatched and the response identifies the missing prerequisite without secret material

### Requirement: Device selection preserves existing polling
ServiceRadar SHALL compile an approved device selection through the existing SNMP profile, target ownership and credential resolver and offer the same preview, apply and disable semantics through a shared authorized domain service and HTTP JSON API.

#### Scenario: Add two drive columns to one member of a shared profile
- **GIVEN** two devices are selected by the same profile and both have interface polling
- **WHEN** an operator previews and applies the same drive selection twice for one device
- **THEN** the preview identifies the effective profile, owner, interval, limits, credential availability and poll cost
- **AND** exactly one eligible agent receives one copy of each requested column for that device
- **AND** both devices retain interface collection and the other gains no drive OIDs

#### Scenario: Explicit target and query target overlap
- **GIVEN** a device matches an explicit target and a profile query
- **WHEN** the operator selects a scalar and a table
- **THEN** preview and compilation agree on the existing winner, credential resolution and merged OID set
- **AND** incompatible definitions are reported with their source and leave active polling unchanged

#### Scenario: Stale, unauthorized or disabled selection
- **WHEN** target ownership, authorization, template definitions or the effective selection change after preview
- **THEN** apply refuses the stale request without changing dispatch
- **AND** a subsequent authorized disable removes only the device additions, updates affected agent configurations and preserves history
- **AND** accepted changes record the actor, target and selection in the audit trail without credentials
