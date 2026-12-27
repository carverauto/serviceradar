## ADDED Requirements

### Requirement: OCSF-aligned passive classification properties and Purdue taxonomy
The system SHALL persist passive classification attributes on devices using a bounded, structured contract aligned with OCSF `type_id`/`type` and optional Purdue level (`0..5`): `device_class`, `vendor_name`, `model`, `firmware_version`, `observed_protocols` (deduplicated, sorted, capped at 32 entries), `classification_confidence` (`0..100`), `classification_pack_version`, `classification_rule_id`, `classification_reason`, `classification_source`, and `classification_evidence` (capped at 16 entries of `{family, signal, rule_id, weight, observed_at, disagreement}`).
Allowed `device_class` labels SHALL include IT/IoT classes (`printer`, `ip_camera`, `nvr`, `voip_phone`, `pbx`, `network_switch`, `router`, `firewall`, `nas`, `media_device`, `speaker`, `mobile`, `tablet`, `laptop`, `desktop`, `server`, `iot_sensor`, `medical_iot`, `unknown`) and OT/ICS/BMS classes (`plc`, `rtu`, `ied`, `hmi`, `scada_server`, `bms_controller`, `vfd_drive`, `io_adapter`, `opc_ua_server`, `historian`, `engineering_workstation`).

#### Scenario: Classified PLC stores structured OCSF and Purdue metadata
- **WHEN** passive classification fuses Modbus FC 43/14 and EtherNet/IP `ListIdentity` for a device
- **THEN** the device persists `device_class: "plc"`, `purdue_level: 1`, `vendor_name`, `model`, `firmware_version`, `observed_protocols: ["ethernet_ip", "modbus_tcp"]`, `classification_confidence`, `classification_pack_version`, and bounded `classification_evidence`

#### Scenario: Evidence and protocol lists remain strictly bounded
- **WHEN** a device accumulates more than 32 protocols or 16 evidence items
- **THEN** persistence retains the bounded highest-priority / most-recent entries without unbounded JSONB growth

### Requirement: Shared rule-pack fusion in core enrichment
`ServiceRadar.Inventory.DeviceEnrichmentRules` SHALL load the same versioned JSON classification rule pack used by `serviceradar-netprobe` under bounded byte-size and nesting limits, rejecting a pack whose SHA-256 over the exact pack file bytes does not match its detached digest. The existing YAML device-enrichment rules (including operator overrides under `/var/lib/serviceradar/rules/device-enrichment/*.yaml`) SHALL remain a separate input decoded under bounded `YAMLDocument.decode/2` limits. Core SHALL fuse passive DPI observations with `MacVendor` IEEE OUI, active SNMP `sysDescr`/`sysObjectID`, mDNS, and Recog evidence using deterministic `(-priority, rule_id)` ordering.

#### Scenario: Core fusion combines passive DHCP and active SNMP evidence
- **WHEN** a device carries both a passive `dhcp` classification signal and an active SNMP `sysObjectID` match
- **THEN** `DeviceEnrichmentRules` fuses both signals deterministically and updates `classification_rule_id`, `classification_confidence`, and `classification_evidence`

### Requirement: API-first classification read and manual override contract
The system SHALL expose passive classification fields and manual classification override actions through a shared Elixir domain service and authenticated, RBAC-protected HTTP/JSON API endpoints (`devices:read` for reads, `devices:write` for manual overrides) before surfacing them in LiveView or client apps.
Manual overrides MUST record `manual` precedence in `attribute_provenance` so subsequent passive classifications cannot overwrite operator corrections. Narrow-scoped mobile/CLI endpoints, if added, MUST be registered in `ServiceRadarWebNGWeb.Auth.NarrowScopes` with positive and negative route tests.

#### Scenario: Manual override persists at manual rank
- **WHEN** an authorized operator overrides a device's `device_class` and `vendor_name` via the HTTP/JSON API
- **THEN** `attribute_provenance` records `manual` strength for those groups
- **AND** subsequent passive DPI classifications leave the overridden fields unchanged
