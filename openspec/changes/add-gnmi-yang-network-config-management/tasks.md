## 1. Database Schema & Ash Resources

- [ ] 1.1 Add additive migration extending `platform.network_config_profiles` (`transport` check `'ssh' | 'telnet' | 'gnmi' | 'auto'`, `gnmi_encoding`, `gnmi_origin`, `gnmi_paths`, `gnmi_tls_mode`, `gnmi_port`, `gnmi_server_name`).
- [ ] 1.2 Extend `platform.network_config_revisions` (`config_format`, `transport_used`, `yang_models`) and `platform.network_config_stanzas` (`yang_path` + partial index, `config_format`).
- [ ] 1.3 Extend `platform.ncm_scripts` (`execution_kind`, `gnmi_operations`, mode check constraints), `platform.ncm_diagnostics` (`execution_kind`, `gnmi_paths`, `gnmi_data_type`, `gnmi_encoding`, mode check constraints), and `platform.ncm_execution_targets` (`transport_used`, `config_format`, `rollback_paths`).
- [ ] 1.4 Update Ash resources `Profile`, `Revision`, `Stanza`, `Script`, `Diagnostic`, and `NcmExecutionTarget` in `elixir/serviceradar_core/lib/serviceradar/network_config/` to match new columns and constraints.
- [ ] 1.5 Verify `network_config_profiles` credential rule FK and guarded deletion checks in `ServiceRadar.Credentials` inventory (unified CNPG credentials only).

## 2. Pure-Go gNMI Driver in `serviceradar-ncm-chasm` (Zero Python)

- [ ] 2.1 Add `github.com/openconfig/gnmi` dependency to root `go.mod` and Bazel deps (`MODULE.bazel` / `BUILD.bazel`).
- [ ] 2.2 Implement `go/cmd/serviceradar-ncm-chasm/gnmi.go` supporting `Capabilities`, `Get` (`CONFIG | STATE | OPERATIONAL | ALL`), and atomic `Set` (`delete`/`replace`/`update`) over gRPC with TLS/mTLS (`mtls`, `tls`, `tls_insecure_skip_verify`, `insecure`) and metadata auth.
- [ ] 2.3 Wire gNMI operations into `executor.go` and extend `relayChunk` (`spool.go`) with optional `transport_used`, `config_format`, `yang_models`, `gnmi_version`, `supported_encodings`, and `capabilities_json` fields while enforcing `<= 64 KiB` return intake and `<= 256 KiB` chunked relay framing.
- [ ] 2.4 Ensure credentials and client private keys stay in RAM only and redact passwords, keys, and `secret_variables` from traces and errors.
- [ ] 2.5 Add in-process fake gNMI gRPC server unit tests (`gnmi_test.go`) covering `Capabilities`, `Get`, atomic `Set`, rollback `Replace`, TLS/mTLS, metadata auth, secret redaction, and chunked relay framing with synthetic fixtures (`192.0.2.x`, ASNs `64496`-`64511`).

## 3. Rust Downparser v3 & NIF Bindings

- [ ] 3.1 Implement `rust/network-config-downparser/src/yang.rs` with deterministic `JSON_IETF`/YANG key canonicalization for stable SHA-256 `content_hash` (leaving stored `body` verbatim).
- [ ] 3.2 Implement YANG subtree decomposition into `ConfigStanza` rows with canonical `yang_path`, `config_format`, and extracted facts for `openconfig-interfaces`, `openconfig-network-instance`, `openconfig-acl`, and `openconfig-system` while populating `InterfaceFact`.
- [ ] 3.3 Add semantic JSON/YANG path diff (`added`/`removed`/`changed` leaf paths) alongside line-anchored unified diff with inline word highlights.
- [ ] 3.4 Extend `compliance.rs` with YANG-path/JSON-value assertions (`yang_path_exists`, `yang_path_absent`, `yang_path_equals`, `yang_path_regex`, `yang_path_cidr`) alongside CLI rules.
- [ ] 3.5 Expose `network_config_v3` functions through `elixir/serviceradar_core/native/network_config_nif/` and `ServiceRadar.NetworkConfig.{Native,Downparser,Diff,Compliance}` with synthetic unit tests.

## 4. Core Compiler, Auto Transport Resolution & Durable Orchestration

- [ ] 4.1 Implement `ServiceRadar.NetworkConfig.GnmiCompiler` sharing `ChasmCompiler.validate_and_split_variables/2`, enforcing JSON-type-safe value interpolation, gNMI/RFC 7951 path key escaping, and redacted dry-run preview output.
- [ ] 4.2 Add transport resolver for `'auto'` profiles and `'dual'` mixed-fleet executions integrating DPI `gnmi.candidate`, `capabilities_cache`, writable config encoding checks, and CNPG `gnmi` credential lookup, with Chasm SSH fallback for `'auto'` only.
- [ ] 4.3 Extend `Orchestrator` and `RelayConsumer` for gNMI `:pre_backup` (`Get(CONFIG)`), atomic `:executing` (`SetRequest` with `<= 64 KiB` size guard), `:post_backup` (`Get(CONFIG)`), `:verifying`, and `:rolling_back` (`SetRequest(replace)`/`delete` from `rollback_paths`), preserving deterministic `return_id` crash recovery.
- [ ] 4.4 Extend `Ingest` to persist `config_format`, `transport_used`, `yang_models`, and stanza `yang_path` verbatim.
- [ ] 4.5 Add core unit tests covering JSON-injection prevention, path key escaping, `secret: true` redaction in previews/traces/paper-trail, `dual` mixed-fleet dispatch, `auto` fallback vs explicit `gnmi` fail-fast, and atomic gNMI rollback.

## 5. API, NarrowScopes & SRQL

- [ ] 5.1 Extend `ServiceRadarWebNG.Ncm` and `NcmController` (`/api/v1/ncm/...`) with `POST /api/v1/ncm/capabilities` (rejecting raw credentials), `POST /api/v1/ncm/scripts/:id/preview` (redacting secrets), semantic diff mode, and `config_format` / `transport_used` / `yang_path` filters.
- [ ] 5.2 Register new routes in `ServiceRadarWebNGWeb.Auth.NarrowScopes` (`ncm.read`, `ncm.operate`) with positive and negative route scope tests.
- [ ] 5.3 Extend `rust/srql/src/query/ncm.rs` and SRQL catalog metadata so `in:network_config_revisions` (`in:config_revisions`) and `in:network_config_stanzas` (`in:config_stanzas`) project and filter `config_format`, `transport_used`, `yang_models`, and `yang_path` under `ncm.configs.view` RBAC.
- [ ] 5.4 Add Rust SRQL unit tests and Elixir API/RBAC tests with synthetic fixtures.

## 6. Web-NG LiveView UI Parity

- [ ] 6.1 Add transport & format badges (`gNMI / YANG`, `SSH / Chasm`, `Telnet / Chasm`) using pure Tailwind v4 and `sr-*` tokens (zero daisyUI).
- [ ] 6.2 Add collapsible JSON/YANG tree viewer and `Semantic Path Diff` / `Raw Unified Diff` toggle in Config Backups and Compare / Diff tabs.
- [ ] 6.3 Upgrade Script and Diagnostic authoring UI with mode switch (`CLI Template` / `gNMI YANG` / `Dual Mixed-Fleet`), interactive YANG op (`update`/`replace`/`delete`) + path + JSON_IETF value editor, and live redacted preview pane.
- [ ] 6.4 Add Device gNMI Capabilities / YANG Models inspector panel on Device Details Configs tab with `Probe Capabilities` trigger.
- [ ] 6.5 Add LiveView tests verifying RBAC enforcement, mode switching, preview redaction, semantic diff toggle, and capability panel rendering.

## 7. Validation & Documentation

- [ ] 7.1 Run `openspec validate add-gnmi-yang-network-config-management --strict` (0 errors, 0 warnings).
- [ ] 7.2 Confirm all examples/fixtures use synthetic RFC 5737/3849/5398 data (`192.0.2.x`, `2001:db8::/32`, `example.net`, ASNs `64496`-`64511`) and zero Python dependencies were introduced.
