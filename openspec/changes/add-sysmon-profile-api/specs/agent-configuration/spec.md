## ADDED Requirements

### Requirement: Automate Host Health profiles
The platform SHALL allow authenticated operators with Host Health management permission and the applicable resource policies to list, read, create, partially update, disable, delete and preview Sysmon profiles through the API, serviceradar-cli and srctl using compiler-enforceable `devices`-only target selectors.

#### Scenario: Configure one device
- **WHEN** an operator previews an enforceable `devices` selector targeting one device UID and then creates a profile with that selector
- **THEN** the preview reports the matching count using the same device-matching rules and matched UID set as the Sysmon compiler without a write and the saved profile is visible to Host Health
- **AND** the normal agent configuration path resolves that profile only for the matched device UID, leaves unrelated devices such as a bundled agent unassigned and applies existing profile priority and local overrides

#### Scenario: Change or remove a profile
- **WHEN** an operator patches only the enabled flag of a profile with an enforceable selector (or no target query) and then deletes the profile
- **THEN** the patch leaves other fields intact and the deleted profile is no longer available
- **AND** each successful change triggers the existing configuration refresh path

#### Scenario: Reject unauthorized or invalid requests
- **WHEN** a caller lacks permission, uses an unrelated narrow scope, or sends an invalid profile, empty preview or unenforceable target selector
- **THEN** the server rejects the request without persisting a change
- **AND** the Sysmon CLI grant does not authorize unrelated API routes

### Requirement: Enforce compiler-parity Host Health target selectors
The platform MUST validate Host Health profile target selectors at one shared boundary across the API and settings UI for preview, profile creation, selector updates and enabling a profile, accepting only `devices` queries whose restrictions the Sysmon compiler can enforce and preserving only explicit `in:devices` as a deliberate fleet-wide target.

#### Scenario: Preview and compiler match the same device UIDs
- **WHEN** an operator previews a valid `devices` selector and saves it on an enabled profile
- **THEN** preview and Sysmon compiler resolution agree on the exact matched device UIDs, not only the aggregate count
- **AND** unrelated devices that do not satisfy the selector remain unassigned

#### Scenario: Allow explicit fleet-wide targeting
- **WHEN** an operator explicitly previews or saves `in:devices` with no additional unenforced clauses
- **THEN** the shared validation boundary accepts the selector as an intentional fleet-wide device target across the API and settings UI

#### Scenario: Reject unenforceable selectors across API and UI
- **WHEN** an operator submits an empty preview, a wrong-entity query (such as `in:agents`), a time-only or time-filtered selector (such as `in:devices time:last_24h`), or a filter field, operator or value unsupported by the Sysmon compiler during preview, profile creation, selector update or enabling a profile through the API or settings UI
- **THEN** the shared boundary rejects the request with a validation error without persisting a change or enabling collection on unrelated devices
- **AND** disabling or deleting an existing profile remains permitted
