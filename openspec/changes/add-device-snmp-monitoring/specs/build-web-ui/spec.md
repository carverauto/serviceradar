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
Device Details SHALL use shared authenticated JSON-backed operations for catalog browsing, custom template creation and vendor template materialization, before-and-after per-agent preview and guarded profile or target configuration (without in-place editing of existing shared templates) with the same RBAC permissions, validation and audit as other clients.

#### Scenario: First setup and source eligibility
- **WHEN** an operator with profile management permission opens the SNMP tab for an unconfigured device, a device under an enabled query profile with empty template input (`No OIDs`), or a profile blocked by conflicting template OIDs
- **THEN** the page explains source eligibility under the active profile-resolution and placement model, distinguishes empty template input from conflicting OID definitions, defaults to the existing effective profile or a limit-checked explicit target when a new profile would have no owning agent or would lose coverage, and provides a searchable catalog covering seeded product, plugin, custom and materializable vendor browsing templates plus arbitrary valid numeric OIDs
- **AND** preview compares before-and-after effective agent configs to distinguish existing interface polls, newly requested readings, query-matched count versus effectively changed targets, unchanged explicit-target overrides, target-limit or capacity blocks, displaced targets, missing prerequisites and conflicting definitions
- **AND** the page distinguishes settings saved, configuration delivered to the agent and first reading received from ordinary polling

#### Scenario: Read-only user
- **WHEN** a viewer without profile management permission inspects readings
- **THEN** authorized values and freshness remain visible without custom template creation, materialization or configuration controls
- **AND** corresponding API mutations are denied
