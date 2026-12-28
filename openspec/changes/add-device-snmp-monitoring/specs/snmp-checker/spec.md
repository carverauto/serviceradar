## ADDED Requirements

### Requirement: SNMP template catalog and vendor materialization
ServiceRadar SHALL preserve fixed-UUID seeding for Standard built-in templates only, expose seeded Standard, plugin, user-defined and unseeded vendor browsing templates for catalog review without active probing, and require explicit materialization with GET or WALK mode validation before vendor browsing entries are attached to UUID-based profiles.

#### Scenario: Materialize a vendor browsing template into a pollable custom template
- **GIVEN** an unseeded vendor catalog entry identified by a browsing slug that contains scalar and table-column OIDs without walk modes
- **WHEN** an authorized operator materializes that vendor entry through the shared domain service or HTTP JSON API
- **THEN** the system creates a validated UUID-backed custom `SNMPOIDTemplate` with `is_builtin: false`, scalar `.0` instances in GET mode and indexed table columns in bounded WALK mode
- **AND** built-in seeding remains restricted to Standard templates with no implicit seeding or automatic polling

#### Scenario: Catalog candidates rely on existing evidence and allow custom OIDs
- **GIVEN** a canonical device with or without prior discovery evidence or `device_snmp_facts` observations and without requiring an interface or local agent
- **WHEN** an authorized caller inspects catalog candidates for that device
- **THEN** each candidate identifies its source (seeded standard, plugin, custom or vendor browsing catalog) and any existing discovery or polling evidence without dispatching SNMP requests
- **AND** a valid custom numeric OID remains selectable for a custom template or explicit target even when no discovery evidence or MIB exists

### Requirement: Device SNMP configuration preserves existing polling
ServiceRadar SHALL preview and apply device SNMP monitoring changes through existing SNMP profiles, UUID-backed templates and explicit targets using the compiler's target ownership, merge precedence and credential resolution through a shared authorized domain service and HTTP JSON API.

#### Scenario: Explicit target preserves interface polling on a shared query profile
- **GIVEN** two devices are selected by the same enabled query profile with interface polling
- **WHEN** an authorized operator previews and applies two drive table columns for one device via an explicit `SNMPTarget` on that profile
- **THEN** the preview identifies the effective profile, owning agent, profile interval, walk limits, credential availability and poll cost
- **AND** the explicit target carries forward the device's existing interface OIDs alongside the drive columns so explicit-over-query target precedence preserves interface polling
- **AND** exactly one eligible agent receives one copy of each requested column for that device while the other device retains interface polling and gains no drive OIDs

#### Scenario: Shared query profile edit discloses fleet impact
- **GIVEN** an enabled query profile matches multiple devices
- **WHEN** an authorized operator previews attaching a UUID-backed template to that shared profile
- **THEN** the preview reports the affected device count, polling agents and existing templates before apply
- **AND** applying the update compiles through existing template resolution and shared OID-set deduplication

#### Scenario: Empty-OID query profile and unconfigured device eligibility
- **GIVEN** an enabled query profile matches a device but has no template OIDs (reported as No OIDs), or no eligible profile matches the device
- **WHEN** an authorized operator previews monitoring setup for that device
- **THEN** the preview reports that an empty-OID query profile compiles zero query targets and guides the operator to attach a validated UUID template, add an explicit target or create a scoped profile
- **AND** conflicting OID definitions or missing credentials are reported with their source without modifying active polling or exposing secret material

#### Scenario: Unauthorized mutations are denied and accepted changes are audited
- **WHEN** a caller without profile management permission submits a materialization or configuration mutation, or an authorized operator saves a valid profile or target update
- **THEN** unauthorized requests are rejected without modifying configuration or disclosing credentials
- **AND** accepted changes trigger standard agent config invalidation and record the actor, device and profile, template or target changes in the audit trail without secret material
