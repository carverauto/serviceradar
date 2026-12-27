## ADDED Requirements

### Requirement: Passive DPI identity safety fences
Passive asset classification updates (`identity_source: "netprobe_asset_classification"`) MUST NEVER match, key `integration_id`, or merge devices by hostname (including DHCP Option 12, NBNS, LLMNR, mDNS instance names, or PROFINET NameOfStation), MUST treat the reporting `agent_id` as an observer excluded from device identifiers (`SourcePolicy.observer_agent_source?/1`), and MUST refuse to anchor or merge on locally administered (randomized) MAC addresses.
Only observations validated against `SegmentScope` MAY bind a source MAC to an IP address.

#### Scenario: Shared hostname never merges two passive devices
- **WHEN** two distinct on-segment devices with burned-in MACs `00:00:5e:00:53:10` and `00:00:5e:00:53:11` advertise the same DHCP Option 12 hostname `printer.example.com`
- **THEN** DIRE keeps them as two distinct canonical devices

#### Scenario: Collector agent_id never merges observed peers onto the agent host
- **WHEN** an agent with `agent_id: "agent-01"` reports passive asset classifications for `192.0.2.30` and `192.0.2.31`
- **THEN** `agent-01` is excluded from identifier lookup and registration for both peers
- **AND** neither peer merges with the `agent-01` device record

#### Scenario: Randomized MAC cannot anchor or merge a classified device
- **WHEN** a passive classification carries locally administered MAC `02:00:5e:00:53:44`
- **THEN** the MAC is excluded from anchoring canonical identity and cannot merge existing devices

### Requirement: Authoritative integrations outrank passive DPI attribute writes
Passive DPI classification writes MUST flow through `AttributeStrength` and `RankedAttributeWrite` (`platform.sr_attribute_write_accepted/4`) at a precedence tier strictly below authoritative integrations and manual edits.
For `vendor` (`vendor_name`, `model`), passive DPI writes, which begin in Phase 3 once the `serviceradar.netprobe.asset_classification.v1` decoder is registered and `netprobe` emission is enabled, MUST rank at `oui` (`strength: 2`, strictly below authoritative `hardware` and `manual`) while recording full classification detail under `metadata.passive_classification`. A dedicated tier strictly between `oui` and `hardware` requires an explicit follow-up migration and MUST NOT use `hardware` rank. For `type` (`type`, `type_id`, `device_role`), passive DPI MUST rank at `observed` (strictly below `snmp`, `platform_inventory`, and `manual`). For `name` (`name`, `hostname`), opted-in passive hostnames MUST rank at `observed` (strictly below `automation_inventory`, `snmp`, `platform_inventory`, and `manual`).

#### Scenario: Authoritative Armis vendor overrides passive DPI
- **WHEN** a device already holds `vendor_name` written by `armis` at authoritative `hardware` rank and passive DPI reports a different vendor
- **THEN** `RankedAttributeWrite` rejects the vendor overwrite while preserving passive `classification_evidence` and `observed_protocols`

#### Scenario: Passive DPI records classification without outranking authoritative or OUI writers
- **WHEN** a device holds an `ieee_oui` vendor write (rank `oui`) and a Phase 3 passive DPI observation reports vendor and model
- **THEN** `RankedAttributeWrite` rejects the equal-rank write from a different source for the whole `vendor` group, leaving `vendor_name` and `model` unchanged
- **AND** the passive vendor and model are preserved under `metadata.passive_classification` without altering `sr_attribute_write_accepted/4`

#### Scenario: Passive DPI fills an eligible vendor group at oui rank
- **WHEN** a device has no recorded `vendor` group strength and a Phase 3 passive DPI observation reports vendor and model
- **THEN** passive DPI fills `vendor_name` and `model` at `oui` rank `2`
- **AND** any later authoritative integration (`hardware`) or `manual` edit replaces them
