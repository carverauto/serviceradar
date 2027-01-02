# Design: Wasm Plugin NCM Configuration Ingestion

## Context
ServiceRadar's NCM architecture has four active foundations:
1. Direct CLI/Chasm backup, stanza decomposition, compliance, and durable execution (`add-chasm-network-config-management`, Proposal 2).
2. Direct gNMI/OpenConfig/YANG multi-transport backups, diffs, and atomic rollback (`add-gnmi-yang-network-config-management`, Proposal 6).
3. 100k-device fleet snapshots, startup-vs-running drift, Zen syslog change detection, and software levels (`add-fleet-ncm-snapshots-change-detection-and-diagnostics`, Proposal 7).
4. Universal Rust `ConfigNode` AST, bundled Go CUE IR (`#DeviceConfig`), config-aware CVE correlation, and Stage 3 Wasm pre-flight probes (`add-config-hub-cue-ir-and-wasm-preflight`, Proposal 8).

Many enterprise networks already run an external NCM (OpenText Network Automation / HPNA, Oxidized, RANCID, SolarWinds NCM, Unimus, or GitOps config repos) and want to:
- Pull stored device configurations from that NCM into ServiceRadar immediately (one-way, read-only) so ServiceRadar's Config Hub, CUE IR, compliance packs, config-aware CVE correlation, and SRQL work without opening new SSH/gNMI sessions to devices.
- Transition devices gradually from the incumbent NCM to native `serviceradar-ncm-chasm` / gNMI without losing revision chronology or causing dual-source config churn.

## Goals / Non-Goals
- **Goals**:
  - Provide a single, provider-neutral Wasm NCM config ingestion contract (`serviceradar.ncm_config_batch.v1`) supported identically in `serviceradar-sdk-go` and `serviceradar-sdk-rust`.
  - Feed every Wasm-ingested config through the exact same `ServiceRadar.NetworkConfig.Ingest.submit/2` pipeline as `serviceradar-ncm-chasm` so Revision dedup, Capture diffs, Stanzas, Rust `ConfigNode` AST, CUE IR `#DeviceConfig`, compliance, startup-vs-running drift, and SRQL work automatically.
  - Keep raw configuration bodies strictly out of `ServiceStatus.details`, logs, and the 512 KiB edge record spool by using `artifact-staging:v1` with chunked streaming and commit-gated cleanup.
  - Prevent source spoofing (derive `source` from host-attested `PluginResultProvenanceV1.plugin_id`) and prevent destructive restores of masked external configs (`secrets_masked: true` -> fail closed).
  - Support smooth phased cut-over from external NCM plugins to native Chasm/gNMI without revision flapping.
  - Complete the first-party `go/cmd/wasm-plugins/opentext-nom` plugin as the reference implementation.
- **Non-Goals**:
  - Two-way write/push/restore back into external NCM tools (this proposal is strictly 1-way ingestion into ServiceRadar; direct device writes remain owned by `serviceradar-ncm-chasm` / gNMI).
  - Having Wasm plugins publish onto `ADDON_RETURNS` or `ADDON_RECORDS` (those subjects belong exclusively to mTLS-attested native add-on instances with `NcmExecutionTarget.return_id` correlation).
  - Running Python anywhere in the ingestion or plugin toolchain.

## Decisions

### Decision 1: Reuse `artifact-staging:v1` -> `WasmPluginResult` -> `PluginIngestor` -> `NetworkConfig.Ingest.submit/2`
- **Choice**: Do NOT introduce a new host ABI call or let Wasm plugins publish to `ADDON_RECORDS`. Instead, generalize the existing `artifact-staging:v1` + `WasmPluginResult` + `PluginIngestor` pipeline and add a typed `serviceradar.ncm_config_batch.v1` schema in both Go and Rust SDKs.
- **Why**:
  - Zero changes needed to the `wazero` host ABI surface (`artifact_open`, `artifact_write`, `artifact_commit`, `artifact_abort`, `submit_result`, `get_target_page`, `http_request` are already shipped and security-hardened).
  - `serviceradar-agent` already prefixes object keys with `agent-artifacts/<agent_id>/<assignment_id>/` and stamps unforgeable `PluginResultProvenanceV1` (`agent_id`, `assignment_id`, `plugin_id`, `plugin_package_id`, `plugin_version`, `content_hash`).
  - `WasmPluginResult` already enforces `OutputGrants.check_current/5`, defers artifact cleanup across retries/DLQ replays, and deletes staged objects in `committed/3` only after primary ledger commit.
  - `PluginIngestor` calls `NetworkConfig.Ingest.submit/2` directly, guaranteeing 100% parity with `serviceradar-ncm-chasm` (`BackupResult.ingest/4`) across dedup, captures, stanzas, CUE IR, compliance, and drift.
- **Alternatives considered**:
  - *New `submit_ncm_config` host ABI function writing to `ADDON_RECORDS`*: Rejected. Mixes Wasm plugin trust boundaries with native add-on mTLS `AddonAssignment` attestation, duplicates chunk reassembly already solved by `artifact-staging:v1`, and requires rolling agent upgrades before any plugin can ship.
  - *Inlining configs in `sdk.Result.details`*: Rejected. Violates secret containment (`ServiceStatus.details` is viewer-readable) and hits the 512 KiB edge spool cap.

### Decision 2: Canonical `serviceradar.ncm_config_batch.v1` Schema & Generalized Object Keys
- **Object key format**:
  - Canonical relative key emitted by SDK: `ncm-config/<config_kind>/<32-hex-attempt>` (host expands to `agent-artifacts/<agent_id>/<assignment_id>/ncm-config/<config_kind>/<32-hex-attempt>` where `<config_kind>` is `running`, `startup`, or `scoped_gnmi`).
  - Legacy `opentext-nom/running-config/<device_id>[/<32-hex>]` keys remain accepted by `PluginIngestor` for rolling-upgrade backwards compatibility.
- **Result envelope (`sdk.Result.NcmConfigBatch` / `details`)**:
  - Carried under a dedicated typed `ncm_config_batch` field (schema `"serviceradar.ncm_config_batch.v1"`) on `serviceradar.plugin_result.v1` (with `PluginIngestor` also accepting legacy `details.running_configs` / `details.kind == "running_config"` payloads).
  - Contains `complete: boolean`, `entries: [NetworkConfigEntry]`, and optional `cursor` / `coverage` telemetry (total targets, unchanged skipped, ingested, failed, truncated).
  - Each `NetworkConfigEntry` contains ONLY metadata + `artifact` ref (never `body`):
    - Identity: `device_uid` (preferred) OR `device_lookup` (`external_source`, `external_device_id`, `management_ip`, `hostname`, `serial`) resolved deterministically by Core via DIRE (refused fail-closed if 0 or >1 devices match).
    - Config classification: `config_kind` (`"running" | "startup" | "scoped_gnmi"`), `config_format` (`"cli_text" | "yang_json_ietf" | "yang_json" | "yang_xml"`, default `"cli_text"`), `vendor_syntax` (optional canonical syntax; falls back to device inventory / downparser auto-detection).
    - External provenance: `retrieved_at` (RFC 3339 timestamp from external NCM), `external_revision_id` (opaque ID such as NA `deviceDataID` or Git SHA), `secrets_masked` (`boolean`, default `false`), `includes_implicit_defaults` (`boolean`, default `false`), optional `yang_models` and `scope_paths`.
    - Staged payload reference: `artifact: {object_key, sha256, size_bytes, content_type}`.
- **Chunked streaming inside both SDKs**:
  - Both Go and Rust SDKs stream payloads in chunks `<= 1 MiB` (safely below `pluginMaxPayloadBytes = 2 MiB`), computing lowercase hex SHA-256 incrementally, rejecting payloads exceeding `16 MiB` (or non-UTF-8 text), aborting the stream on any write/commit failure, and preserving all previously committed artifact refs inside a `complete: false` result so Core deletes every staged object.

### Decision 3: Host-Attested Source, `'external_ncm'` Transport, and Masked-Revision Restore Guard
- **Unforgeable `source`**:
  - `PluginIngestor` derives `source` strictly from `PluginResultProvenanceV1.plugin_id` (`"wasm:" <> plugin_id`, e.g. `"wasm:opentext-nom"`, `"wasm:oxidized-ncm"`), rejecting/ignoring any caller-supplied `source` string that tries to claim `"ncm-chasm"` or another plugin ID. Existing `"opentext-nom"` queries remain matched via an explicit legacy alias or prefix filter.
- **`transport_used = 'external_ncm'`**:
  - Extend the `CHECK` constraint on `network_config_revisions.transport_used` and `network_config_captures.transport_used` to allow `'external_ncm'` in addition to `'ssh'`, `'telnet'`, `'gnmi'`, and `NULL`.
  - `PluginIngestor` always stamps `transport_used: "external_ncm"`. In `TargetTransportValidator`, restoring a revision with `transport_used == "external_ncm"` NEVER infers a direct device transport from the revision; operators must explicitly resolve via an enabled native SSH/gNMI profile (and only when `secrets_masked == false`).
- **Hard guard on masked configs (`secrets_masked`)**:
  - Add `secrets_masked boolean NOT NULL DEFAULT false` and `external_revision_id text` to `network_config_revisions`.
  - When a Wasm plugin pulls a masked config (such as OpenText NA `show config -mask`), it sets `secrets_masked: true`.
  - `TargetTransportValidator` and `NcmController` MUST reject any `:restore` or rollback targeting a revision with `secrets_masked == true` with `{:error, :cannot_restore_masked_revision}` (HTTP 422), because pushing masked placeholders (`****`) to a network device breaks authentication, SNMP, BGP MD5, and routing keys.
  - Unmasked verbatim external backups (`secrets_masked: false`) remain protected behind `ncm.configs.view` RBAC and scrubbed in `body_searchable` by `platform.ncm_scrub_searchable/2`, and CAN be restored via a native Chasm/gNMI profile once cut over.

### Decision 4: Phased Cut-Over Coexistence (Anti-Flapping Precedence)
- **Problem**: During a phased migration from OpenText NA (or Oxidized/RANCID) to native ServiceRadar Chasm/gNMI, a device cut over to native polling may still appear in the external NCM's scheduled pull. If both pipelines write revisions to the same `(device_uid, config_kind)`, masked NA configs and unmasked Chasm configs (or slightly different headers) would alternate every cycle, generating false config-change alerts and noisy diff history.
- **Solution**:
  - Add `supersede_external_ncm boolean NOT NULL DEFAULT true` to `network_config_profiles` (configurable via API and UI).
  - When `PluginIngestor` receives an external config for `(device_uid, config_kind)`, it checks whether the device is actively managed by an enabled native profile with `supersede_external_ncm == true` that has recorded at least one successful native (`ssh`/`telnet`/`gnmi`) capture for `(device_uid, config_kind)` (or an explicit per-device/profile native-authoritative override).
  - If superseded, `PluginIngestor` returns `:ok` (settled, so the staged artifact is deleted cleanly on commit and no retry loop occurs), skips writing a duplicate/conflicting revision, and increments a structured telemetry counter (`serviceradar.ncm.external_ingest.superseded`) routed through `rust/telemetry-writer` (never legacy Elixir `EventWriter`).
  - Operators running side-by-side shadow validation can set `supersede_external_ncm: false` on the native profile until ready to cut over.

### Decision 5: Completing `go/cmd/wasm-plugins/opentext-nom` as Reference Implementation
- Upgrade `go/cmd/wasm-plugins/opentext-nom`:
  1. Adopt `sdk.StageNetworkConfig` / `sdk.NetworkConfigBatch` (chunked streaming <= 1 MiB/chunk, up to 16 MiB configs).
  2. Support `config_kinds` (`["running"]` default; `["running", "startup"]` supported by selecting NA's startup block type alongside `configuration`).
  3. Map OpenText NA device `driverName` / `vendor` / `model` / `os` into canonical ServiceRadar `vendor_syntax` (`cisco_ios`, `cisco_iosxe`, `cisco_iosxr`, `cisco_nxos`, `arista_eos`, `juniper_junos`, `paloalto_panos`, `fortinet_fortios`, `mikrotik_routeros`, `hp_procurve`, `aruba_aos_cx`, etc.).
  4. Populate `retrieved_at` from NA `createDate` and `external_revision_id` from NA `deviceDataID`.
  5. Add configurable `mask_secrets` (default `true` for least-privilege read-only sync; opt-in `false` omits `-mask` for verbatim cut-over backups), always setting `secrets_masked` honestly on every emitted entry.
  6. Add scheduled incremental sync action `opentext-nom.config.sync` (`producer-schedule:v1` + `get_target_page`) bounded by `max_targets` and `run_budget_seconds`, comparing each device's latest NA `deviceDataID` against the delivered last-known `external_revision_id` watermark so unchanged devices require only `list config` (never `show config`) and skip artifact staging completely.
  7. Keep every new or modified source file `<= 500 LOC`.

## Risks / Trade-offs
- **Risk**: Large external NCM fleets (100k devices) overwhelming `datasvc` object store if every device stages unchanged configs every run.
  -> **Mitigation**: Incremental watermark check (`external_revision_id` / `retrieved_at` delivered in target metadata via `get_target_page`), bounded `max_targets` and `run_budget_seconds` per run, and immediate artifact deletion in `WasmPluginResult.committed/3`.
- **Risk**: Malicious or buggy third-party Wasm plugin claiming `secrets_masked: false` on a masked config, or attempting to spoof `"ncm-chasm"`.
  -> **Mitigation**: Core derives `source` exclusively from host-attested `PluginResultProvenanceV1.plugin_id` (ignoring guest-claimed `source`) and enforces manifest capability `ncm-config-ingest:v1` + `plugins.approve` capability review before any plugin can ingest configs. Additionally, `TargetTransportValidator` performs heuristic masked-placeholder checks (`****`, `<masked>`, `***REDACTED***`) as defense-in-depth warning/gate before CLI restore.
- **Risk**: Cross-repo SDK version skew between `serviceradar-sdk-go`, `serviceradar-sdk-rust`, and `serviceradar`.
  -> **Mitigation**: Define the exact `serviceradar.ncm_config_batch.v1` JSON schema and conformance fixtures identically in both SDK repos and Core; bump Go/Rust SDK dependencies in `serviceradar` via standard Bazel/Cargo/Go module updates once SDK tags are cut.

## Migration Plan
1. Land database migration adding `'external_ncm'` to `transport_used` check constraints, `secrets_masked` and `external_revision_id` on `network_config_revisions`, and `supersede_external_ncm` on `network_config_profiles`.
2. Generalize `PluginIngestor`, `WasmPluginResult`, `Manifest`, `TargetTransportValidator`, SRQL (`rust/srql/src/query/ncm.rs` + `integration_tests/srql/tests/fixtures/schema.sql`), and NCM API/UI while keeping legacy `opentext-nom` v0.1.13 payloads 100% backwards-compatible.
3. Land typed NCM config helpers and conformance tests in `serviceradar-sdk-go` and `serviceradar-sdk-rust`, tag new SDK releases, and update `go.mod` / `Cargo.toml` / Bazel deps.
4. Upgrade `go/cmd/wasm-plugins/opentext-nom` to v0.2.0 using the new Go SDK helper and publish via the verified `wasm-plugins.yml` workflow.

## Open Questions
- None blocking proposal approval; default `mask_secrets: true` on `opentext-nom` and `supersede_external_ncm: true` on native profiles are safe, operator-overridable defaults.
