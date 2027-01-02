# Change: Add Wasm Plugin NCM Configuration Ingestion (One-Way External NCM Bridge, Go/Rust SDKs, and OpenText NA Parity)

## Why
Not every network operator is ready to replace an incumbent NCM platform (OpenText Network Automation / HPNA, Oxidized, RANCID, SolarWinds NCM, Unimus, or Git-backed config archives) with direct device polling via `serviceradar-ncm-chasm` or gNMI on day one. Operators need a one-way, read-only bridge that lets first-party and third-party Wasm plugins pull stored device configurations from existing NCM systems into the exact same ServiceRadar NCM pipeline (`NetworkConfig.Ingest` -> `Revision` / `Capture` / `Stanza` / Rust `ConfigNode` AST / CUE IR `#DeviceConfig` / compliance / startup-vs-running drift / SRQL) -- both for long-term coexistence and for zero-history-loss phased cut-over to native Chasm/gNMI polling.

Today, ServiceRadar already has the secure artifact-staging path (`artifact-staging:v1` -> `datasvc` Object Store -> `WasmPluginResult` -> `ServiceRadar.NetworkConfig.PluginIngestor`), but it is locked strictly to `opentext-nom` (`running-config` only, hardcoded `source: "opentext-nom"`, hardcoded object-key pattern, no `vendor_syntax` / `config_format` / `retrieved_at` / `startup` / `secrets_masked` / `includes_implicit_defaults` propagation), neither `serviceradar-sdk-go` nor `serviceradar-sdk-rust` offers a typed streaming NCM config helper, and `go/cmd/wasm-plugins/opentext-nom` only supports small on-demand masked running-config fetches (single-write <= 2 MiB, no startup configs, no vendor syntax mapping, no scheduled incremental sync).

## What Changes
- **Provider-Neutral Wasm NCM Config Contract (`serviceradar.ncm_config_batch.v1`)**:
  - Generalize `ServiceRadar.NetworkConfig.PluginIngestor` and `WasmPluginResult` so ANY approved Wasm plugin with `artifact-staging:v1` and `ncm-config-ingest:v1` capability can stage and emit `running`, `startup`, or `scoped_gnmi` configurations into `NetworkConfig.Ingest.submit/2` -- the same canonical ingest pipeline used by `serviceradar-ncm-chasm`.
  - Generalize host-scoped object-key authorization to `agent-artifacts/<agent_id>/<assignment_id>/ncm-config/<config_kind>/<32-hex-attempt>` while preserving backwards compatibility with legacy `opentext-nom/running-config/<device_id>[/<32-hex>]` keys.
  - Derive revision `source` strictly from host-attested `PluginResultProvenanceV1.plugin_id` (canonical `"wasm:<plugin_id>"`, with `"opentext-nom"` preserved/normalized for legacy compatibility) so no Wasm plugin can spoof `"ncm-chasm"` or another plugin.
  - Propagate full NCM v2/v3 metadata (`config_kind`, `config_format`, `vendor_syntax`, `retrieved_at`, `external_revision_id`, `secrets_masked`, `includes_implicit_defaults`, `yang_models`, `scope_paths`) into `NetworkConfig.Ingest.submit/2`, and support deterministic DIRE device correlation when a plugin supplies `external_device_id` / `management_ip` / `hostname` instead of a pre-resolved `device_uid` (failing closed on ambiguity).
- **External NCM Provenance, Masked-Config Restore Guard, and Cut-Over Precedence**:
  - Extend `network_config_revisions` and `network_config_captures` `transport_used` check constraints to accept `'external_ncm'` (alongside `'ssh'`, `'telnet'`, `'gnmi'`, and `NULL`), stamped by `PluginIngestor` for all Wasm-ingested configs.
  - Add `secrets_masked boolean NOT NULL DEFAULT false` and `external_revision_id text` to `network_config_revisions`, project them in SRQL (`in:network_config_revisions`) and the NCM HTTP/JSON API, and **fail closed** (`:cannot_restore_masked_revision`) in `TargetTransportValidator` / `Orchestrator` whenever an operator attempts to restore or roll back a revision with `secrets_masked == true`.
  - Add phased cut-over anti-flapping precedence (`supersede_external_ncm` on `Profile`, default `true` once a native Chasm/gNMI capture succeeds for `(device_uid, config_kind)`, with explicit `coexist` shadow option) plus read-only external-source status in the API/UI so operators can migrate fleets incrementally from an external NCM to native Chasm/gNMI without revision ping-pong or history loss.
- **Typed Go and Rust Wasm SDK Helpers (`serviceradar-sdk-go` & `serviceradar-sdk-rust`)**:
  - Add `serviceradar.ncm_config_batch.v1` types, builders, chunked artifact streaming (`<= 1 MiB` per `artifact_write`, up to `16 MiB` per config, streaming SHA-256, automatic abort on error, committed-ref preservation on partial batch failure), and `local_host` test harness support to **both** `serviceradar-sdk-go` and `serviceradar-sdk-rust`.
  - Keep config bodies strictly out of `sdk.Result.Details` and `ServiceStatus.details` by construction.
- **Complete First-Party OpenText NA Wasm Plugin (`go/cmd/wasm-plugins/opentext-nom`)**:
  - Migrate `opentext-nom.config.retrieve` onto the new Go SDK `StageNetworkConfig` / `NetworkConfigBatch` helper (chunked streaming, supporting >2 MiB configs).
  - Add `startup` config retrieval alongside `running` (`config_kinds`, default `["running"]`), canonical `vendor_syntax` mapping from OpenText NA driver/vendor/OS fields, `retrieved_at` (`createDate`), and `external_revision_id` (`deviceDataID`).
  - Make `mask_secrets` configurable (`default: true` keeping `-mask` for read-only compliance posture; opt-in `false` omitting `-mask` for verbatim cut-over backups, always setting `secrets_masked` accurately so Core enforces the restore guard).
  - Add bounded scheduled incremental sync (`opentext-nom.config.sync` via `producer-schedule:v1` + `get_target_page`) using [per-kind capture watermarks](../../../go/cmd/wasm-plugins/opentext-nom/docs/configuration.md#sync-an-srql-selection) so large fleets can skip redundant downloads within `max_targets` and `run_budget_seconds`.

## Impact
- Affected specs:
  - `network-config-management` (added requirements: external NCM provenance, masked-revision restore guard, cut-over anti-flapping precedence, DIRE correlation, SRQL/API/UI parity)
  - `wasm-plugin-system` (added requirements: provider-neutral `serviceradar.ncm_config_batch.v1` staged-artifact ingestion, host-attested source binding, bounded scheduled incremental NCM sync)
  - `plugin-sdk-go` (added requirements: typed NCM config staging & batch builder + local test harness)
  - `plugin-sdk-rust` (added requirements: typed NCM config staging & batch builder + local test harness)
- Affected repositories and code:
  - `carverauto/serviceradar`:
    - `elixir/serviceradar_core/lib/serviceradar/network_config/plugin_ingestor.ex` (and modular submodules <= 500 LOC)
    - `elixir/serviceradar_core/lib/serviceradar/network_config/{revision.ex,capture.ex,profile.ex,ingest.ex,orchestrator/target_transport_validator.ex}`
    - `elixir/serviceradar_core/priv/repo/migrations/<ts>_add_wasm_ncm_config_ingestion.exs`
    - `elixir/serviceradar_core/lib/serviceradar/edge/projectors/wasm_plugin_result.ex`
    - `elixir/serviceradar_core/lib/serviceradar/plugins/manifest.ex`
    - `elixir/web-ng/lib/serviceradar_web_ng_web/controllers/api/ncm_controller.ex` & LiveView NCM provenance/cut-over badges
    - `rust/srql/src/query/ncm.rs` & `integration_tests/srql/tests/fixtures/schema.sql`
    - `go/cmd/wasm-plugins/opentext-nom/`
  - `carverauto/serviceradar-sdk-go`: `sdk/ncm_config.go`, `sdk/ncm_config_test.go`, `sdk/result.go`, `sdk/local_artifact.go`
  - `carverauto/serviceradar-sdk-rust`: `src/ncm_config.rs`, `src/result.rs`, `src/local.rs`, `src/conformance.rs`
- Related changes:
  - `add-chasm-network-config-management` (Proposal 2)
  - `add-gnmi-yang-network-config-management` (Proposal 6)
  - `add-fleet-ncm-snapshots-change-detection-and-diagnostics` (Proposal 7)
  - `add-config-hub-cue-ir-and-wasm-preflight` (Proposal 8)
  - `interface-config-compliance` (existing OpenText NOM interface check spec)
