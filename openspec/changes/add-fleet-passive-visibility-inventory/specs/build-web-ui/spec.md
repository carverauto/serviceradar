## ADDED Requirements

### Requirement: Fleet Passive Visibility Workbench Page
The web-ng application SHALL provide a `/security/visibility` LiveView workbench nested under the existing `Security` navigation area (alongside `/security/threat-intel`) that displays Observed L7 Protocols, Classification Coverage & Evidence Families, JA4/HASSH/OS Fingerprint Pivots, Sensor Vantage Coverage, and Recent Passive Changes using the shared `PassiveVisibility` domain service.
Every protocol, evidence-family, confidence-tier, fingerprint, and passive-OS row MUST link to a filtered `/devices` SRQL view.

#### Scenario: Security analyst drills from protocol inventory to matching devices
- **WHEN** an authorised user opens `/security/visibility` and clicks the `ssh` protocol row
- **THEN** the browser navigates to `/devices` with the SRQL query `in:devices dpi_protocol:ssh` applied

#### Scenario: Cross-links expose the workbench from Security, Devices, and Settings
- **WHEN** an authorised user visits `/security`, `/devices`, or `/settings/networks/visibility-profiles`
- **THEN** each page provides a direct navigation link to `/security/visibility`

### Requirement: Quick-Filter Chips on Devices Inventory
The `/devices` LiveView page SHALL display passive visibility quick-filter chips (`Passive-only`, `Passive Classified`, `Unclassified`, `Has JA4`, `Has HASSH`, `OT / ICS Protocols`) that toggle corresponding SRQL predicates in the query bar and preserve shareable URL parameters.

#### Scenario: Clicking a quick-filter chip applies its SRQL predicate
- **WHEN** an operator clicks the `Unclassified` chip on `/devices`
- **THEN** the query bar updates to include `unclassified:true` and the table reloads matching devices
- **AND** clicking the active chip again removes the predicate

### Requirement: Device Details Passive Classification Evidence Chain
The Device Details `Network Visibility` view (`DeviceLive.VisibilityComponents`) SHALL display the `ClassificationRulePack` decision chain (rule-pack version, confidence tier, winning signal, and contributing signals with authority weights), a dynamic table of all observed `metadata.dpi` protocols with "Find peers" links, passive OS ensemble details including disagreement indicators, `Recog` passive banner matches, and DHCP Option 12/60 attributes.

#### Scenario: Operator inspects why a device was classified passively
- **WHEN** a device carries `metadata.classification_chain` with multiple contributing signals
- **THEN** the Device Details page renders the rule-pack version, confidence tier, winning family, and each signal's authority weight, confidence, sensor agent, interface, and selected status

#### Scenario: Device with more than nine or non-legacy DPI protocols renders every entry
- **WHEN** a device reports `metadata.dpi` entries such as `gnmi.candidate`, `rtsp_onvif`, and `modbus_tcp`
- **THEN** the DPI table displays every reported protocol with category badge, count, confidence, timestamp, and a "Find peers" link to `/devices`

#### Scenario: Device with DHCP identity attributes and randomized MAC shows provenance warning
- **WHEN** a device has DHCP Option 12 hostname, Option 60 vendor class, and a locally administered MAC flag
- **THEN** the Network Visibility panel displays the DHCP attributes and a randomized-MAC indicator

### Requirement: Guided Hypervisor Bridge and SPAN Interface Selection
The `VisibilityProfilesLive` create/edit form and `netprobe` add-on assignment UI SHALL present interfaces reported by assigned agents grouped by type (`bridge`, `physical`, `vlan`, `bond`), highlight hypervisor bridges (such as `vmbr0`) for passive east-west inspection, preserve deny-by-default allowlist validation (rejecting `any` and `*`), and display inline guidance for Hypervisor Bridge capture versus optional Switch SPAN/Mirror capture.

#### Scenario: Operator selects a Proxmox/KVM bridge interface
- **WHEN** an agent reports `vmbr0` (bridge) and `ens18` (physical)
- **THEN** the Visibility Profile form offers selectable chips/checkboxes grouped by interface type with guidance recommending `vmbr0` for hypervisor east-west and broadcast visibility

#### Scenario: Wildcard interface entry remains rejected
- **WHEN** an operator enters `any` or `eth*` in the manual fallback interface input
- **THEN** validation rejects the save and surfaces an inline error message
