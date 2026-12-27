## ADDED Requirements

### Requirement: Inventory and Device Details passive classification surfacing
The Inventory view and Device Details Network Visibility card (`visibility_components.ex`) SHALL display `device_class`, `vendor_name`, `model`, `firmware_version`, `purdue_level` (when set), `observed_protocols`, `classification_confidence`, `classification_pack_version`, and per-family `classification_evidence` breakdown (including disagreement badges when evidence families conflict).
The `@dpi_protocols` display catalog MUST cover all enabled Phase 1 and Phase 2 protocols.

#### Scenario: Device Details displays classification evidence and disagreement
- **WHEN** an operator views a device whose high-weight `ot_identity` evidence conflicts with high-weight `snmp` evidence
- **THEN** the Network Visibility card shows the winning `device_class`, Purdue level, firmware version, confidence, observed protocol badges, and both evidence entries with a visible disagreement indicator

### Requirement: Visibility Profiles expose passive classification controls
The Visibility Profiles settings UI (`visibility_profiles_live/`) SHALL group Phase 1 IT/IoT and Phase 2 OT/ICS/BMS protocol toggles clearly and expose `max_events_per_sec`, `cpu_budget_pct`, `sample_interval_ms`, `allow_passive_host_creation`, and per-field `dpi.capture.*` opt-ins with safe defaults (OT dissectors, `allow_passive_host_creation`, and `dpi.capture.*` off by default).

#### Scenario: Creating a profile keeps OT and host-creation toggles off by default
- **WHEN** an operator opens the new Visibility Profile form
- **THEN** all Phase 2 OT dissectors, `allow_passive_host_creation`, and `dpi.capture.*` flags default to `false`

### Requirement: Atlas semantic asset-class badges and filter facet
Atlas (`bitmap_source.ex` and `god_view_nif/src/bitmap_index.rs`) SHALL render passive `device_class` and `purdue_level` badges on topology nodes and provide an additive semantic `"asset_class"` filter facet while preserving the existing numeric `"device_class"` facet (`type_id`) for backward compatibility with saved views.

#### Scenario: Existing numeric Atlas device_class filter keeps working
- **WHEN** a saved Atlas view filters on `device_class:"10"` (OCSF Switch)
- **THEN** the view returns the exact same matching nodes as before
- **AND** filtering on `asset_class:"plc"` returns passively classified PLC nodes
