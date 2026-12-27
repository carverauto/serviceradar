## ADDED Requirements

### Requirement: Run playbooks from explicit device selections
ServiceRadar SHALL offer authorized operators a single-device and multi-device playbook action on `/devices` with an exact server-reviewed preview and distinct check and apply actions.

#### Scenario: Patch a cross-site selection
- **WHEN** the user chooses Upgrade Linux packages for selected devices
- **THEN** show each selected device exactly once grouped by site with eligibility, account, reboot behavior and counts
- **AND** require explicit confirmation for the exact mode and selected devices before any dispatch

#### Scenario: Invalid or changed target
- **WHEN** a selection contains a blocked, ambiguous, stale or unauthorized target or changes after review
- **THEN** refuse the entire dispatch and show a safe actionable reason without revealing unauthorized resources
- **AND** require an explicit revised selection and fresh preview before running

### Requirement: One approval without technical inputs
ServiceRadar SHALL discover and verify configuration across inventories for a one-time, revocable approval with no required typed fields, preserving separate existing permissions for membership, approval, launch and scheduling.

#### Scenario: Administrator approves the suggested configuration
- **WHEN** a permitted administrator reviews an unambiguous verified mapping
- **THEN** one approval records the displayed scope, immutable evidence and audit reference without manual IDs, hashes, credentials, tickets, expiry settings or JSON
- **AND** approval alone neither starts a job nor schedules one

#### Scenario: Routine use or drift
- **WHEN** an operator returns to run an approved playbook
- **THEN** recheck current user permissions and live evidence through dispatch and reuse only unchanged approved scope without repeated setup
- **AND** block revoked, expired, unverifiable or changed authority with a readable difference and route to the permitted reviewer

#### Scenario: Request without approval authority
- **WHEN** an operator lacks approval rights
- **THEN** offer a scoped request instead of an approval control and reject direct approval requests from that user

### Requirement: Live and attributable progress
ServiceRadar SHALL expose safe operation-scoped per-device progress to authorized UI and CLI readers with identical permission enforcement.

#### Scenario: Watch a running play
- **WHEN** verified AWX events arrive or a viewer reconnects
- **THEN** show queue state, current safe task, elapsed time, last observation and outcome per device without duplicates or secrets
- **AND** stop reporting immediately on loss of read access

#### Scenario: Interrupted package change
- **WHEN** execution evidence is incomplete after a mutation may have started
- **THEN** distinguish unknown state from confirmed success, show the hold and reconciliation path, and prevent automatic retries
