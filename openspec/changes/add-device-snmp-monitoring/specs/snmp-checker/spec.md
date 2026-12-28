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
ServiceRadar SHALL preview and apply device SNMP monitoring changes through guarded SNMP profile and explicit-target mutations (creating and attaching validated UUID-backed templates without in-place editing of existing shared templates) by comparing actual effective before-and-after compiled configs per eligible agent under the active profile-resolution, target-placement or ownership, target-limit or capacity, merge and credential-resolution rules, rejecting any profile or explicit-target mutation that would exceed target limits or lose existing coverage, through a shared authorized domain service and HTTP JSON API.

#### Scenario: Explicit target preserves interface polling on a shared query profile
- **GIVEN** two devices are selected by the same enabled query profile under the active assignment model with interface polling and spare target-limit or capacity headroom
- **WHEN** an authorized operator previews and applies two drive table columns for one device via a new explicit `SNMPTarget` on that profile
- **THEN** the preview identifies the effective profile, owning agent(s), profile interval, walk limits, credential availability and poll cost
- **AND** the explicit target carries forward the device's existing interface OIDs alongside the drive columns so explicit-over-query target precedence preserves interface polling
- **AND** the assigned owning agent(s) receive one copy of each requested column for that device while the other device retains interface polling and gains no drive OIDs

#### Scenario: Explicit target blocked when it would exceed target limits or lose coverage
- **GIVEN** an enabled query profile is already at its active per-agent target limit where adding an explicit `SNMPTarget` for an already-matched device increases the pre-merge target count above `snmp_max_targets`
- **WHEN** an authorized operator previews or attempts to apply that explicit target through the shared domain service or HTTP JSON API
- **THEN** preview reports the target-limit refusal and resulting coverage loss across the profile
- **AND** apply rejects the mutation without writing the target or dropping existing interface polling

#### Scenario: Shared query profile edit separates matched count from effective impact
- **GIVEN** an enabled query profile matches multiple devices under the active assignment model, including one device already overridden by an explicit `SNMPTarget`
- **WHEN** an authorized operator previews attaching a UUID-backed template to that shared profile
- **THEN** the before-and-after preview separately reports total query-matched devices, devices whose effective compiled target will change, unchanged explicit-target overrides that retain their existing OIDs and any ineligible, uncovered or skipped devices
- **AND** applying the update compiles through existing template resolution and shared OID-set deduplication without claiming the explicit target changed

#### Scenario: New profile preview checks active assignment and coverage displacement
- **GIVEN** an operator proposes a new profile that, under the active profile-resolution or placement model, receives no owning agent or displaces unrelated targets or interface polling
- **WHEN** the preview compares effective before-and-after compiled configs per eligible agent
- **THEN** the preview reports the unpolled target or displaced coverage
- **AND** the workflow directs the operator to the existing effective profile or a limit-checked explicit target and refuses coverage-losing mutations

#### Scenario: Empty template input, conflicting OIDs and unconfigured eligibility are distinct
- **GIVEN** a device is under an enabled query profile whose templates name no OIDs (`No OIDs`), under a profile whose non-empty template OIDs conflict on the same canonical OID (`ambiguous_oid`), or not covered by any eligible profile under the active assignment model
- **WHEN** an authorized operator previews monitoring setup for that device
- **THEN** an empty-OID query profile is reported as **No OIDs** with guidance to attach a validated UUID template or add a limit-checked explicit target
- **AND** a conflicting-OID profile is distinguished from **No OIDs**, identifies the conflicting OID and its sources, and directs the operator to resolve the conflict instead of attaching another template
- **AND** missing prerequisites (such as no eligible profile, unreachable host or missing credentials) are reported without modifying active polling or exposing secret material

#### Scenario: Identical column names with different WALK bounds
- **GIVEN** two templates define the same canonical OID and counter name with different compiled `max_rows` or `walk_timeout_seconds` values
- **WHEN** an operator previews or applies the combination
- **THEN** preview identifies both source template IDs and names, the OID and the differing bounds, and apply rejects the conflict without changing polling
- **AND** identical compiled definitions from distinct templates still produce one poll

#### Scenario: Rollback restores original source and mutations are RBAC-checked and audited
- **WHEN** a caller without profile management permission submits a mutation, an authorized operator saves a valid change, or an operator rolls back newly created versus pre-existing resources
- **THEN** unauthorized requests are rejected without modifying configuration or disclosing credentials
- **AND** accepted changes trigger standard config invalidation and record the actor, device, custom template creation and profile or target changes in the audit trail without secret material
- **AND** rollback removes a newly created explicit target, disables or removes a newly created profile, or reverts only the template attachments or OIDs added to a pre-existing profile or target without mutating shared templates
- **AND** the original polling source resumes and facts and history remain readable
