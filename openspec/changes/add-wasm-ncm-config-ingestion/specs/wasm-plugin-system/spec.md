## ADDED Requirements

### Requirement: Provider-Neutral Staged NCM Config Result Contract
The Wasm plugin platform SHALL support a `ncm-config-ingest:v1` manifest capability (requiring `artifact-staging:v1` and staged capability approval under `plugins.approve`) and a canonical `serviceradar.ncm_config_batch.v1` result payload that references staged configuration objects without ever inlining configuration bodies into `ServiceStatus.details` or edge record bodies.

#### Scenario: Plugin manifest declaring ncm-config-ingest:v1 without artifact-staging:v1 is rejected
- **GIVEN** a Wasm plugin manifest that declares `ncm-config-ingest:v1` but omits `artifact-staging:v1`
- **WHEN** `ServiceRadar.Plugins.Manifest` validates the manifest
- **THEN** validation fails with a manifest error requiring `artifact-staging:v1` for NCM config ingestion

#### Scenario: Generalized object key authorization enforces agent and assignment ownership
- **GIVEN** an approved plugin assignment `assign-1` running on `agent-1`
- **WHEN** the plugin emits a `serviceradar.ncm_config_batch.v1` entry referencing `agent-artifacts/agent-1/assign-1/ncm-config/startup/0123456789abcdef0123456789abcdef`
- **THEN** `PluginIngestor` authorizes and downloads the object from `datasvc`
- **AND** any reference pointing outside `agent-artifacts/agent-1/assign-1/` or containing path traversal segments is refused with `:running_config_artifact_key_not_owned` or `:running_config_artifact_key_invalid`

#### Scenario: Partial batch staging failure preserves committed artifact references for cleanup
- **GIVEN** a Wasm plugin staging a batch of 5 device configurations where device 3 fails artifact upload after devices 1 and 2 committed
- **WHEN** the plugin submits its terminal result with `complete: false` and the committed refs for devices 1 and 2
- **THEN** `PluginIngestor` refuses the incomplete batch without ingesting partial revisions and `WasmPluginResult` deletes the staged objects for devices 1 and 2 once the refusal is committed

### Requirement: Complete OpenText NA Reference Wasm NCM Config Plugin
The first-party `opentext-nom` Wasm plugin MUST support chunked `serviceradar.ncm_config_batch.v1` config staging for both `running` and `startup` configs, canonical `vendor_syntax` mapping, `retrieved_at` and `external_revision_id` provenance, configurable `mask_secrets` (default `true`, setting `secrets_masked` accurately), and a bounded scheduled incremental sync action (`opentext-nom.config.sync`) alongside on-demand `opentext-nom.config.retrieve`.

#### Scenario: Scheduled OpenText NA incremental sync skips unchanged revisions
- **GIVEN** an `opentext-nom.config.sync` producer schedule delivering a page of devices with per-kind capture watermarks compatible with the requested masking mode in target metadata
- **WHEN** OpenText NA `list config` reports the same latest `deviceDataID` for device A and a newer `deviceDataID` for device B
- **THEN** the plugin skips `show config` and artifact staging for device A, retrieves and chunks device B's config via the Go SDK NCM helper, and reports unchanged and synced counts in batch coverage metadata

#### Scenario: OpenText NA unmasked cut-over mode marks secrets_masked false
- **GIVEN** an `opentext-nom` config sync rule explicitly configured with `mask_secrets: false` and `config_kinds: ["running", "startup"]`
- **WHEN** the plugin retrieves configurations from OpenText NA
- **THEN** it omits the `-mask` flag on `show config`, stages both `running` and `startup` configs as chunked artifacts, sets `secrets_masked: false` on each entry, and never includes raw config text in `ServiceStatus.details` or plugin logs
