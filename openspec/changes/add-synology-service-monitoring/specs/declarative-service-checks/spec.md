## ADDED Requirements

### Requirement: Resolve approved service inventory consistently
The control plane SHALL use one authorized service inventory resolver for preview, assignment compilation and evaluation of inventory-backed service targets.

#### Scenario: Two services on one device
- **GIVEN** two approved services associated with one device have distinct target IDs and endpoints
- **WHEN** the check is compiled and evaluated without a test loader
- **THEN** each path uses the same target keys, endpoints and authorized agent associations
- **AND** each target receives only the access required by its check
- **AND** a failure and subsequent recovery of one target leaves the other target's state and alert history unchanged

#### Scenario: Failed resolution
- **WHEN** lookup fails, a selection is stale or a selector is unsupported
- **THEN** the system reports the reason and dispatches no newly authorized work
- **AND** no previous instance is pruned or marked recovered because of that error

#### Scenario: Existing checks remain compatible
- **GIVEN** existing singleton, device and static service bindings
- **WHEN** the inventory resolver is introduced
- **THEN** existing valid targets retain their endpoint semantics, identity and history

### Requirement: Operator-controlled activation of discovered services
The system SHALL provide authorized API and UI operations to list, preview, apply and disable selected service monitoring using the same domain service, validation, scope, permissions and audit rules.

Candidates discovered by any approved source, including separately gated optional sources such as container discovery, MUST reuse these same inventory, selection, alert, API, SRQL and credential boundaries without creating parallel registries or activating sources without explicit operator consent.

#### Scenario: Select only one candidate
- **GIVEN** two unmonitored candidates on a device with no prior status history
- **WHEN** an authorized operator applies the same selection twice
- **THEN** only the selected candidate is monitored and exactly one corresponding check binding exists
- **AND** its identity, device association, source, freshness and selection state are queryable through authorized SRQL

#### Scenario: Additional gated discovery source reuses shared boundaries
- **GIVEN** a device already has package candidates and an operator explicitly opts into an approved read-only container source
- **WHEN** container candidates are ingested and previewed on that device
- **THEN** they appear through the same authorized inventory, preview, selection, alert, API, SRQL and credential boundaries
- **AND** newly discovered candidates remain unmonitored until explicitly selected and approved

#### Scenario: Prevent unauthorized target changes
- **WHEN** a caller lacks permission or changes an approved target, agent or credential outside the authorized selection
- **THEN** no assignment, credential grant or active monitoring change is made

#### Scenario: Opt out
- **WHEN** the operator disables a selected check and another inventory refresh completes
- **THEN** the check stays disabled, no new dispatch occurs and prior results remain accessible
