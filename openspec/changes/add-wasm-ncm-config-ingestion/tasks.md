## 1. Schema, Provenance, and Core NCM Ingestion
- [ ] 1.1 Add migration extending `network_config_revisions` and `network_config_captures` `transport_used` constraints to allow `'external_ncm'`, adding `secrets_masked boolean NOT NULL DEFAULT false` and `external_revision_id text` (indexed by `(device_uid, config_kind, external_revision_id)` where not null) on `network_config_revisions`, and adding `supersede_external_ncm boolean NOT NULL DEFAULT true` on `network_config_profiles`.
- [ ] 1.2 Update `ServiceRadar.NetworkConfig.Revision`, `Capture`, `Profile`, and `Ingest.submit/2` to accept and persist `transport_used: "external_ncm"`, `secrets_masked`, `external_revision_id`, `includes_implicit_defaults`, `retrieved_at`, `config_format`, `vendor_syntax`, `yang_models`, and `scope_paths`.
- [ ] 1.3 Generalize `ServiceRadar.NetworkConfig.PluginIngestor` (decomposed into focused modules `<= 500 LOC`) to support `serviceradar.ncm_config_batch.v1` alongside legacy `opentext-nom` payloads, enforce `ncm-config-ingest:v1` manifest capability, authorize `agent-artifacts/<agent_id>/<assignment_id>/ncm-config/<config_kind>/<32-hex>` keys (plus legacy `opentext-nom/running-config/...`), derive `source` strictly from host-attested `PluginResultProvenanceV1.plugin_id`, and stamp `transport_used: "external_ncm"`.
- [ ] 1.4 Add deterministic fail-closed DIRE device lookup when an entry omits `device_uid` and supplies `device_lookup` (`external_source`, `external_device_id`, `management_ip`, `hostname`, `serial`).
- [ ] 1.5 Enforce masked-revision restore guard (`{:error, :cannot_restore_masked_revision}`) and non-inference of `'external_ncm'` transport in `TargetTransportValidator` and `Orchestrator`.
- [ ] 1.6 Implement native-authority cut-over precedence (`supersede_external_ncm`) in `PluginIngestor`, settling superseded external configs cleanly (with `committed/3` artifact deletion) and emitting structured telemetry via `rust/telemetry-writer`.
- [ ] 1.7 Update `ServiceRadar.Plugins.Manifest` to recognize and validate the `ncm-config-ingest:v1` capability (requiring `artifact-staging:v1` and capability review under `plugins.approve`).

## 2. SRQL, API-First Surface, NarrowScopes, and Web-NG UI Parity
- [ ] 2.1 Update `rust/srql/src/query/ncm.rs`, `rust/srql/src/query/ncm_tests.rs`, and `integration_tests/srql/tests/fixtures/schema.sql` to project, filter, and sort `secrets_masked`, `external_revision_id`, and `transport_used:external_ncm` on `in:network_config_revisions`.
- [ ] 2.2 Update NCM HTTP/JSON API presenters (`NcmController`), `NarrowScopes`, and MCP schema to expose `secrets_masked`, `external_revision_id`, `transport_used: "external_ncm"`, `supersede_external_ncm` profile setting, and HTTP 422 `:cannot_restore_masked_revision` errors.
- [ ] 2.3 Update Web-NG NCM revision list/detail and profile UI (pure Tailwind v4 + `sr-*`) to display external NCM source badges (`Wasm: <plugin_id>`), masked-config indicators (disabling the Restore action with explanation when `secrets_masked: true`), and the `Supersede external NCM imports` cut-over toggle on profiles.

## 3. Go and Rust Wasm Plugin SDKs (`serviceradar-sdk-go` & `serviceradar-sdk-rust`)
- [ ] 3.1 Add `serviceradar.ncm_config_batch.v1` types (`NetworkConfigBatch`, `NetworkConfigEntry`, `DeviceLookup`, `ConfigKind`, `ConfigFormat`), `StageNetworkConfig` chunked streaming helper (`<= 1 MiB` per `artifact_write`, max `16 MiB`, incremental SHA-256, auto-abort on error), and `Result.WithNcmConfigBatch` / `AddNcmConfigEntry` to `serviceradar-sdk-go`, plus `local_host` test harness support and unit tests.
- [ ] 3.2 Add matching `serviceradar.ncm_config_batch.v1` types, `stage_network_config` chunked streaming helper, `Result::with_ncm_config_batch`, `local` test harness support, and cross-SDK JSON conformance tests to `serviceradar-sdk-rust`.
- [ ] 3.3 Tag/update SDK dependencies in `serviceradar` (`go.mod`, `Cargo.toml`, Bazel module/crate mirror).

## 4. Reference First-Party OpenText NA Wasm Plugin (`go/cmd/wasm-plugins/opentext-nom`)
- [ ] 4.1 Migrate `opentext-nom.config.retrieve` onto `sdk.StageNetworkConfig` / `sdk.NetworkConfigBatch`, adding chunked streaming (>2 MiB support) and declaring `ncm-config-ingest:v1` in `plugin.yaml`.
- [ ] 4.2 Add `config_kinds` (`running` and `startup`), OpenText NA driver/vendor/OS -> canonical `vendor_syntax` mapping, `retrieved_at` (`createDate`), `external_revision_id` (`deviceDataID`), and configurable `mask_secrets` (`default: true`, setting `secrets_masked` accurately).
- [ ] 4.3 Add bounded scheduled incremental sync action `opentext-nom.config.sync` (`producer-schedule:v1`, `get_target_page`, `max_targets`, `run_budget_seconds`) with per-device `deviceDataID` watermark skip for unchanged configs, and comprehensive synthetic Go unit tests.

## 5. Verification
- [ ] 5.1 Run full Elixir core & web-ng unit/DB tests, Rust SRQL unit & integration tests, Go SDK + `opentext-nom` tests, Rust SDK conformance tests, and `make test` via RBE.
- [ ] 5.2 Validate end-to-end 1-way Wasm config ingestion into Revision -> Capture -> Stanza -> CUE IR `#DeviceConfig` -> Compliance -> SRQL, masked restore rejection, and native cut-over supersession.
