## ADDED Requirements

### Requirement: Automate Host Health profiles
The platform SHALL allow authenticated operators with Host Health management permission and the applicable resource policies to list, read, create, partially update, disable, delete and preview Sysmon profiles through the API, serviceradar-cli and srctl.

#### Scenario: Configure one device
- **WHEN** an operator previews a device selector and then creates a profile with that selector
- **THEN** the preview reports matching devices without a write and the saved profile is visible to Host Health
- **AND** the normal agent configuration path applies existing profile priority and local overrides

#### Scenario: Change or remove a profile
- **WHEN** an operator patches only the enabled flag and then deletes the profile
- **THEN** the patch leaves other fields intact and the deleted profile is no longer available
- **AND** each successful change triggers the existing configuration refresh path

#### Scenario: Reject unauthorized or invalid requests
- **WHEN** a caller lacks permission, uses an unrelated narrow scope, or sends an invalid profile or preview
- **THEN** the server rejects the request without persisting a change
- **AND** the Sysmon CLI grant does not authorize unrelated API routes
