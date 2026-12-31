## ADDED Requirements

### Requirement: Extensible Multi-Protocol DPI Metadata Normalization
`ServiceRadar.Inventory.DpiPayload` SHALL normalize any validated lowercase DPI protocol identifier (including dotted names such as `gnmi.candidate` matching `[a-z0-9_.-]{1,48}`) into `metadata.dpi.<protocol>` without relying on a hardcoded protocol atom allowlist, and `ServiceRadar.Inventory.DpiProtocolCatalog` MUST classify known protocols into categories and segment sensitivity classes.

#### Scenario: Dotted flat DPI metadata keys preserve the full protocol identifier
- **WHEN** ingestion receives flat keys `dpi.gnmi.candidate.count` and `dpi.gnmi.candidate.confidence`
- **THEN** `DpiPayload.enrich_metadata/1` stores the entry under `metadata["dpi"]["gnmi.candidate"]` with parsed numeric `count` and `confidence`

#### Scenario: Unrecognized protocol key is sanitized and retained safely
- **WHEN** ingestion receives a valid lowercase key not yet in `DpiProtocolCatalog`
- **THEN** it is preserved under `metadata["dpi"]` and assigned category `other` during inventory aggregation

### Requirement: Passive Classification Decision-Chain Metadata Contract
When passive classification evaluates a device using `ClassificationRulePack`, the system SHALL preserve existing flat `classification_source`, `classification_rule_id`, `classification_confidence`, and `classification_reason` keys and SHALL write a bounded `metadata.classification_chain` object containing `rule_pack_id`, `rule_pack_version`, `confidence_tier`, `winning_family`, `winning_rule_id`, `decided_at`, and at most 20 contributing `signals` entries ordered by authority weight and recency.
Lower-authority passive signals MUST NOT overwrite classification fields owned by higher-authority sources (such as active SNMP, controller integrations, or manual operator overrides).

#### Scenario: Passive classification records winning signal and runner-up evidence
- **WHEN** `ClassificationRulePack` evaluates `ot_identity` and `tcp_p0f` signals on a device with no higher-authority owner
- **THEN** flat `classification_*` metadata reflects the winning `ot_identity` rule
- **AND** `metadata.classification_chain.signals` records both signals with their authority weights, confidence values, and `selected` flags

#### Scenario: Higher-authority source retains ownership of device type
- **WHEN** a device already has its type set by an authoritative source such as SNMP or manual operator override
- **THEN** passive classification leaves the top-level device type unchanged while retaining the passive decision chain as corroborating metadata

### Requirement: Extended Passive Fingerprint and DHCP Identity Normalization
`ServiceRadar.Inventory.PassiveFingerprintPayload` SHALL normalize `ssh` (`hassh`, `hassh_server`, `hassh_match`), ensemble `os` (`family`, `name`, `version_range`, `confidence`, `agreement_count`, `disagreement`), passive `recog` banner matches, and `dhcp` identity attributes (Option 12 hostname, Option 60 vendor class, message type, parameter request list) alongside existing `tcp`, `tls`, and `http` entries.

#### Scenario: Passive SSH HASSH and Recog banner metadata are normalized
- **WHEN** a passive fingerprint observation carries `HASSH` and passive `Recog` HTTP/SSH banner fields
- **THEN** `PassiveFingerprintPayload.enrich_metadata/1` populates normalized nested maps under `metadata.passive_fingerprint.ssh` and `metadata.passive_fingerprint.recog`

#### Scenario: DHCP Option 12 and 60 attributes are preserved for display
- **WHEN** a passive DHCP observation carries Option 12 hostname and Option 60 vendor class string
- **THEN** the normalized device metadata retains those fields under `metadata.passive_fingerprint.dhcp` without altering strong-identity anchor rules
