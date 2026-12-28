## ADDED Requirements

### Requirement: SNMP template catalog and vendor materialization
ServiceRadar SHALL preserve missing-only fixed-UUID seeding for Standard and any other explicitly seeded product templates, expose seeded, plugin, user-defined and unseeded vendor browsing templates for catalog review without active probing, and require explicit conversion with GET or WALK mode validation before unseeded browsing entries are attached to UUID-based profiles.

#### Scenario: Materialize an unseeded vendor browsing template into a pollable custom template
- **GIVEN** an unseeded vendor catalog entry identified by a browsing slug that contains scalar and table-column OIDs without walk modes
- **WHEN** an authorized operator materializes that vendor entry through the shared domain service or HTTP JSON API
- **THEN** the system creates a validated UUID-backed custom `SNMPOIDTemplate` with `is_builtin: false`, scalar `.0` instances in GET mode and indexed table columns in bounded WALK mode
- **AND** built-in seeding remains limited to missing explicitly seeded product templates under fixed UUIDs with no implicit seeding or automatic polling

#### Scenario: Catalog candidates rely on existing evidence and allow custom OIDs
- **GIVEN** a canonical device with or without prior discovery evidence or `device_snmp_facts` observations and without requiring an interface or local agent
- **WHEN** an authorized caller inspects catalog candidates for that device
- **THEN** each candidate identifies its source (seeded product, plugin, custom or unseeded vendor browsing catalog) and any existing discovery or polling evidence without dispatching SNMP requests
- **AND** a valid custom numeric OID remains selectable for a custom template or explicit target even when no discovery evidence or MIB exists

### Requirement: Device SNMP configuration preserves existing polling
ServiceRadar SHALL preview and apply device SNMP monitoring changes through existing SNMP profiles, UUID-backed templates and explicit targets by comparing actual effective before-and-after compiled configs per eligible agent (resolving each agent's profile from its host device and `agent_ids` before target expansion, ownership and credential resolution) through a shared authorized domain service and HTTP JSON API.

#### Scenario: Explicit target preserves interface polling on a shared query profile
- **GIVEN** two devices are selected by the same enabled query profile resolved by an eligible agent with interface polling
- **WHEN** an authorized operator previews and applies two drive table columns for one device via a new explicit `SNMPTarget` on that profile
- **THEN** the preview identifies the effective profile, owning agent, profile interval, walk limits, credential availability and poll cost
- **AND** the explicit target carries forward the device's existing interface OIDs alongside the drive columns so explicit-over-query target precedence preserves interface polling
- **AND** exactly one eligible agent receives one copy of each requested column for that device while the other device retains interface polling and gains no drive OIDs

#### Scenario: Shared query profile edit separates matched count from effective impact
- **GIVEN** an enabled query profile resolved by an eligible agent matches multiple devices, including one device already overridden by an explicit `SNMPTarget`
- **WHEN** an authorized operator previews attaching a UUID-backed template to that shared profile
- **THEN** the before-and-after preview separately reports total query-matched devices, devices whose effective compiled target will change, unchanged explicit-target overrides that retain their existing OIDs and any skipped devices
- **AND** applying the update compiles through existing template resolution and shared OID-set deduplication without silently claiming the explicit target changed

#### Scenario: New profile preview checks agent-host resolution and coverage displacement
- **GIVEN** an operator proposes a new higher-priority profile whose query matches only a remote device or matches an agent host currently resolving another profile
- **WHEN** the preview compares effective before-and-after compiled configs per eligible agent
- **THEN** the preview reports when no agent resolves the new profile or when an agent switching to the new profile would displace unrelated targets or interface polling
- **AND** the workflow directs the operator to the existing effective profile or an explicit target when the proposed new profile cannot preserve coverage

#### Scenario: Empty-OID query profile and unconfigured device eligibility
- **GIVEN** an eligible agent resolves an enabled query profile with no template OIDs (reported as No OIDs), or no eligible agent resolves an enabled profile covering the device
- **WHEN** an authorized operator previews monitoring setup for that device
- **THEN** the preview reports that an empty-OID query profile compiles zero query targets and guides the operator to attach a validated UUID template to the resolved profile, add an explicit target on it or configure an eligible profile with prerequisites checked
- **AND** conflicting OID definitions or missing credentials are reported with their source without modifying active polling or exposing secret material

#### Scenario: Rollback restores original source and mutations are RBAC-checked and audited
- **WHEN** a caller without profile management permission submits a mutation, an authorized operator saves a valid change, or an operator rolls back newly created versus pre-existing resources
- **THEN** unauthorized requests are rejected without modifying configuration or disclosing credentials
- **AND** accepted changes trigger standard config invalidation and record the actor, device and profile, template or target changes in the audit trail without secret material
- **AND** rolling back a newly created explicit target or profile removes or disables that resource so the original polling source resumes (whereas rolling back edits to a pre-existing profile or target reverts only the added templates or OIDs) while keeping facts and history readable
