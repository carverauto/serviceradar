## ADDED Requirements

### Requirement: Provider-Neutral Wasm NCM Config Ingestion Pipeline Parity
The control plane MUST ingest staged configurations emitted by any approved Wasm plugin declaring `ncm-config-ingest:v1` and `artifact-staging:v1` through the same canonical `ServiceRadar.NetworkConfig.Ingest.submit/2` pipeline used by `serviceradar-ncm-chasm`, producing content-addressed `Revision` rows, chronological `Capture` diffs, Rust `ConfigNode` AST and stanza records, CUE IR `#DeviceConfig` projections (when enabled), compliance evaluations, and startup-vs-running drift signals.

#### Scenario: Third-party Oxidized Wasm plugin ingests running and startup configs
- **GIVEN** an approved Wasm plugin `oxidized-ncm` declaring `artifact-staging:v1` and `ncm-config-ingest:v1`
- **WHEN** the plugin stages a `running` and `startup` configuration for `sr:leaf-01.example.net` with `vendor_syntax: "arista_eos"`, `config_format: "cli_text"`, `secrets_masked: false`, and `external_revision_id: "git-abc123"`
- **THEN** `PluginIngestor` verifies agent/assignment object-key ownership, SHA-256, and UTF-8, hands each body to `NetworkConfig.Ingest.submit/2`, persists `Revision` and `Capture` rows with `source: "wasm:oxidized-ncm"` and `transport_used: "external_ncm"`, decomposes stanzas, evaluates compliance packs, triggers CUE IR projection when available, and deletes the staged objects only in `WasmPluginResult.committed/3`

#### Scenario: Unchanged external config deduplicates revision and appends unchanged capture
- **GIVEN** a device whose latest `running` revision already has the same normalized `content_hash`
- **WHEN** an approved NCM Wasm plugin stages an identical configuration body
- **THEN** `NetworkConfig.Ingest.submit/2` reuses the existing `Revision` row, updates `last_verified_at`, records a `Capture` row with `changed: false`, and cleans up the staged artifact after commit

### Requirement: Host-Attested External NCM Provenance and Fail-Closed Device Correlation
The control plane SHALL derive `source` strictly from host-attested `PluginResultProvenanceV1.plugin_id`, SHALL stamp `transport_used` as `"external_ncm"`, and SHALL resolve omitted `device_uid` entries via deterministic DIRE correlation that refuses ambiguous or unmatched entries fail-closed.

#### Scenario: Plugin cannot spoof ncm-chasm or another plugin source
- **GIVEN** an approved Wasm plugin whose host-attested `PluginResultProvenanceV1.plugin_id` is `"custom-rancid"`
- **WHEN** the plugin emits a `serviceradar.ncm_config_batch.v1` payload whose metadata claims `source: "ncm-chasm"`
- **THEN** `PluginIngestor` ignores the guest-claimed source and persists `source: "wasm:custom-rancid"` and `transport_used: "external_ncm"`

#### Scenario: Ambiguous external device lookup fails closed
- **GIVEN** a `serviceradar.ncm_config_batch.v1` entry with no `device_uid` and a `device_lookup` hostname matching two distinct canonical devices in inventory
- **WHEN** `PluginIngestor` processes the entry
- **THEN** the entry is refused with `:ncm_config_device_ambiguous`, no `Revision` or `Capture` is created, and the staged artifact is retained until the refusal is durably recorded

### Requirement: Masked External Revision Restore Guard
The control plane MUST persist `secrets_masked` (`boolean`, default `false`) on `network_config_revisions` and MUST reject any restore or rollback execution targeting a revision with `secrets_masked: true` or inferring a direct device transport from `transport_used: "external_ncm"`.

#### Scenario: Operator attempts to restore a masked OpenText NA revision
- **GIVEN** a `Revision` ingested from OpenText NA with `secrets_masked: true` and `transport_used: "external_ncm"`
- **WHEN** an operator requests a `:restore` execution referencing that revision via the NCM API or LiveView UI
- **THEN** `TargetTransportValidator` rejects the request fail-closed with `{:error, :cannot_restore_masked_revision}` (HTTP 422) and dispatches no commands to any agent

#### Scenario: Unmasked external revision can be restored after cut-over to native SSH or gNMI
- **GIVEN** a `Revision` ingested from an external NCM with `secrets_masked: false` and `transport_used: "external_ncm"` for a `juniper_junos` device that now has an enabled native SSH profile and credentials
- **WHEN** an operator requests a `:restore` execution referencing that revision
- **THEN** `TargetTransportValidator` does not infer `"external_ncm"` as a device transport, resolves the explicit native SSH transport through `TransportResolver`, and permits the restore execution

### Requirement: Phased Cut-Over Native Precedence and Anti-Flapping
The control plane SHALL support a configurable `supersede_external_ncm` policy on `network_config_profiles` (default `true`) that settles incoming external Wasm configurations as skipped once an enabled native Chasm or gNMI profile has recorded a successful native capture for the same `(device_uid, config_kind)`, preventing dual-source revision flapping during phased migration.

#### Scenario: Native Chasm capture supersedes subsequent external Wasm pulls by default
- **GIVEN** device `sr:core-01.example.net` matches an enabled native SSH `Profile` with `supersede_external_ncm: true` and has a successful `running` capture with `transport_used: "ssh"`
- **WHEN** an OpenText NA Wasm plugin subsequently delivers a `running` config for `sr:core-01.example.net`
- **THEN** `PluginIngestor` settles the entry without writing a new `Revision` or `Capture`, deletes the staged artifact on `committed/3`, and emits a superseded metric through `rust/telemetry-writer`

#### Scenario: Shadow coexistence mode allows side-by-side external and native captures
- **GIVEN** device `sr:core-01.example.net` matches an enabled native `Profile` with `supersede_external_ncm: false`
- **WHEN** an external NCM Wasm plugin delivers a `running` config for `sr:core-01.example.net`
- **THEN** `PluginIngestor` ingests the revision normally into `NetworkConfig.Ingest.submit/2` with `transport_used: "external_ncm"`

### Requirement: External NCM SRQL, API-First, NarrowScopes, and UI Parity
The system MUST project `secrets_masked`, `external_revision_id`, and `transport_used: "external_ncm"` across SRQL (`in:network_config_revisions`), the RBAC-protected NCM HTTP/JSON API (including `NarrowScopes` and MCP), and Web-NG NCM revision and profile views.

#### Scenario: Operator queries masked external revisions via SRQL
- **GIVEN** revisions ingested from both `serviceradar-ncm-chasm` and an OpenText NA Wasm plugin
- **WHEN** an operator executes `in:network_config_revisions transport_used:external_ncm secrets_masked:true`
- **THEN** SRQL returns only the masked Wasm-ingested revisions with `source`, `transport_used`, `secrets_masked`, and `external_revision_id` projected in each result payload
