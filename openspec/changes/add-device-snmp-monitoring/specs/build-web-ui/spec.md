## ADDED Requirements

### Requirement: Device Details SNMP tab
Device Details SHALL show authorized device SNMP readings, their polling source and their freshness independently of interface inventory, traps, plugins and sysmon.

#### Scenario: Storage device with no interfaces
- **GIVEN** a device with a temperature scalar, indexed drive temperatures, drive names and pool state codes
- **WHEN** an operator opens the SNMP tab
- **THEN** the scalar shows its value, unit and sample time and the tables show one row per full index with matching names and decoded states
- **AND** expanding a numeric cell opens history scoped to that device, column and row
- **AND** no storage row appears as a network port

#### Scenario: Incomplete vendor metadata
- **GIVEN** a custom OID without a MIB, two rows with the same label and an unknown enum code
- **WHEN** results render
- **THEN** numeric OIDs, full row indexes and raw codes remain visible and the rows stay separate
- **AND** a missing or stale label cannot assign a new reading to an earlier component

#### Scenario: Lost data or failed polling
- **WHEN** the most recent poll times out, is denied or reaches a walk limit
- **THEN** the tab distinguishes stale data and incomplete coverage from healthy, failed, zero and unsupported readings
- **AND** it retains last observation times and offers only actions permitted to the viewer

### Requirement: Configure device monitoring from Device Details
Device Details SHALL use shared authenticated JSON-backed operations for selection and support checks with the same permissions, validation and audit as other clients.

#### Scenario: First setup
- **WHEN** an operator with profile management permission opens the SNMP tab for an unconfigured device
- **THEN** the page offers a scoped profile setup path and a searchable catalog
- **AND** preview distinguishes existing, newly requested, blocked and conflicting readings
- **AND** the page distinguishes settings saved, configuration applied and first reading received

#### Scenario: Read-only user
- **WHEN** a viewer without management or diagnostics permission inspects readings
- **THEN** authorized values remain visible without configuration or active check controls
- **AND** corresponding API mutations and active checks are denied
