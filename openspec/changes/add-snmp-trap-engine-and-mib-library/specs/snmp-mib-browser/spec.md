## ADDED Requirements

### Requirement: SNMP objects are shown by name
The web UI SHALL show an SNMP object's name and decoded value first, with the numeric OID as secondary detail, on: the log list and stream, trap detail, events and alerts promoted from traps, the device page Object ID, device enrichment rules, the SNMP target and OID template editors, and the SNMP walker. Traps stored before translation was available SHALL be translated when they are read.

#### Scenario: Trap detail
- **WHEN** a user opens a stored `linkDown` trap
- **THEN** the page shows the trap name, its description, and a table of object names and decoded values
- **AND** the numeric OIDs are available on request

#### Scenario: Older trap in the log list
- **WHEN** the log list contains a trap that was stored untranslated and its MIB is loaded
- **THEN** its message in the list uses the names

#### Scenario: Unresolved object
- **WHEN** no loaded MIB defines an object
- **THEN** the page shows the longest known prefix by name, at least the registered vendor, and links to the MIB upload

### Requirement: MIB browser
The web UI SHALL provide a MIB browser that shows the OID tree and finds objects by name, OID and description. Each object SHALL have a stable address that other pages can link to.

#### Scenario: Browse a large tree
- **WHEN** a user expands a node
- **THEN** only its children are loaded

#### Scenario: Search by OID with an instance
- **WHEN** a user searches for `1.3.6.1.2.1.2.2.1.8.7`
- **THEN** the browser opens `ifOperStatus` and shows `7` as the instance

#### Scenario: One module name in two packs
- **WHEN** two vendors ship different modules under one name
- **THEN** the browser lists both and shows the vendor of each

### Requirement: SNMP walker
The web UI SHALL let an authorised user walk a subtree of an inventory device through an agent, with SNMPv1, v2c or v3. Results SHALL be delivered in pages on request, SHALL NOT be limited by a hidden row count, and SHALL always end with a stated reason.

#### Scenario: Complete walk
- **WHEN** the device reports the end of the subtree
- **THEN** the walk is shown as complete with its row count

#### Scenario: Device returns an error
- **WHEN** the device answers with an SNMP error part-way through
- **THEN** the walk is shown as incomplete with the error, the last OID and a resume action

#### Scenario: Viewer leaves
- **WHEN** the user closes the page
- **THEN** the agent stops the walk

### Requirement: Walker credentials and scope
The walker SHALL accept an inventory device rather than a free-form address, SHALL read only, and SHALL use the reusable credential that polling would use. The agent SHALL check that the target address matches the grant. The credential SHALL NOT reach the browser, a stored command or a log.

#### Scenario: Unauthorised user
- **WHEN** a user without the walk permission requests a walk
- **THEN** core refuses it before contacting an agent

#### Scenario: Credential is stored inline
- **WHEN** the device's SNMP credential is stored on the device, target or profile and is not reusable
- **THEN** the walk is refused with a link to convert the credential, and nothing is sent to the agent

#### Scenario: Agent too old
- **WHEN** the selected agent or its gateway does not support walks
- **THEN** the UI says which one must be upgraded and sends nothing
