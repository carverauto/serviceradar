## 1. Universal Rust `ConfigNode` AST Front-Ends (`rust/network-config-downparser`)
- [x] 1.1 Define canonical `ConfigNode` AST (`path`, `tag`, `attrs`, `line_span`, `children`, `raw`) and implement the 5 universal syntax front-ends (`indent`, `brace`, `set`, `xml`, `json_ietf`) in separate modules (`<= 500 LOC` each) while preserving 100% backward compatibility with existing `ServiceRadar.NetworkConfig.Native` exports.
- [x] 1.2 Expose `Native.parse_to_ast/2` through the Rustler `parse_to_ast_json/2` binding with bounded recursion depth, byte-size limits, and synthetic round-trip fixture tests across Cisco IOS/NX-OS, Arista EOS, Juniper Junos (XML & set), PAN-OS XML, Aruba AOS-CX, FortiOS, and OpenConfig JSON_IETF.
- [x] 1.3 Add opt-in implicit-default capture flag (`capture_implicit_defaults`, e.g. `show running-config all`) to NCM profiles and Chasm vendor capture recipes, persisting `includes_implicit_defaults` provenance on revisions.

## 2. Bundled Go CUE Evaluator (`serviceradar-cue-eval`) & OTP Worker Pool
- [x] 2.1 Implement `go/cmd/serviceradar-cue-eval` wrapping upstream `cuelang.org/go` with framed stdio, strict per-call timeouts, a `GOMEMLIMIT` soft memory limit, pure in-memory CUE evaluation (no disk/network imports), and unit/race/fuzz tests (`<= 500 LOC` per production file).
- [x] 2.2 Add Bazel build rules bundling `serviceradar-cue-eval` directly inside the `core-elx` container image (no extra Kubernetes Deployment or sidecar container).
- [x] 2.3 Implement `ServiceRadar.NetworkConfig.CueEvalPool` in `elixir/serviceradar_core` supervising bounded `serviceradar-cue-eval` workers over OTP `Port` with crash recovery, deadline enforcement, and metrics emission.

## 3. Declarative CUE Vendor Projection Packs & `#DeviceConfig` IR
- [x] 3.1 Add CNPG migration (`uuidv7()` PKs) for `platform.ncm_cue_packs` and `platform.ncm_device_ir_snapshots`, including ed25519 `UploadSignature` provenance, verbatim `unmodeled_stanzas`, and `ncm.configs.view` RBAC gating (modeled `#DeviceConfig` secrets use `#SecretMeta` by CUE schema design).
- [x] 3.2 Implement canonical `#DeviceConfig` CUE base schema (interfaces, VRFs, BGP/OSPF/IS-IS, AAA/IdP/RADIUS/TACACS+, NTP/DNS/Syslog, ordered `[...#ACLEntry]` / `[...#PrefixListEntry]`, management services, TLS/PKI, `#ExternalDependency`, `#CveRule`, `#PreflightContract`).
- [x] 3.3 Author and validate first-party data-only CUE Vendor Projection Packs (Cisco IOS/IOS-XE, Cisco NX-OS, Arista EOS, Juniper Junos XML/set, PAN-OS XML, Aruba AOS-CX, FortiOS, OpenConfig gNMI) with ingest, compliance, and egress render tests using 100% synthetic configs.
- [x] 3.4 Wire automatic IR projection on revision ingest (see `IrProjector.project_revision/2` for cache reuse) and egress rendering into the existing `serviceradar-ncm-chasm` + `AshStateMachine`/`AshOban` execution pipeline.

## 4. Config-Aware Security & Zero-False-Positive CVE Correlation
- [ ] 4.1 Add CNPG migration (`uuidv7()` PKs) for `platform.ncm_cve_config_posture` and implement the Tier 1/2/3 correlator joining `endpoint_vulnerability_assessments`, `#DeviceConfig` IR `#CveRule` predicates (respecting `requires_implicit_defaults`), and `netprobe` open-port reachability.
- [ ] 4.2 Ship built-in CUE security hygiene rules (`no login`, Telnet, Cisco Type 7 / weak hashes, factory default credentials, unauthenticated HTTP/SNMP write) and one-click hardening proposal generation routed through Config Gate.
- [ ] 4.3 Emit Config Hub posture and drift telemetry/events through NATS JetStream and `rust/telemetry-writer` with deterministic RFC 9562 UUIDv7 event IDs (zero Elixir `EventWriter`).

## 5. Wasm-Powered 3-Stage Extrinsic Pre-Flight Verification
- [ ] 5.1 Extend `serviceradar-agent`'s `wazero` Wasm plugin runtime with an on-demand correlation-ID one-shot pre-flight execution trigger enforcing `probe_mode: "read_only"`, strict host/port allowlists, `SecretBroker` credential injection, and bounded timeouts/memory.
- [ ] 5.2 Add pre-flight probe compilation targeting the shipped signed `io.serviceradar.declarative-check-runner` (OIDC/OAuth2 dry-run token exchange, Vault metadata, TLS/gateway handshake, TCP, DNS) plus first-party signed Wasm probe plugins for RADIUS, TACACS+, and NTP (`UploadSignature` + Solution Pack `plugin_dependencies`).
- [ ] 5.3 Add CNPG migrations (`uuidv7()` PKs) for `platform.ncm_preflight_rules`, `platform.ncm_preflight_runs`, and `platform.ncm_preflight_probe_results`.
- [ ] 5.4 Implement the 3-Stage Extrinsic Pre-Flight Orchestrator (Stage 1 semantic `#ExternalDependency` diff trigger, Stage 2 Dgraph Atlas + CNPG + StarRocks NetFlow/`netprobe` resolution, Stage 3 Wasm edge probe + device-VRF Chasm diagnostic dispatch) with TOCTOU dual-run (`impact_review` + `pre_commit_gate`) and RBAC-audited break-glass override (`ncm.preflight.override`).

## 6. API-First, SRQL, `NarrowScopes`, `/mcp`, and Config Hub Web-NG UI
- [ ] 6.1 Add shared Elixir domain services, authenticated RBAC-protected HTTP/JSON APIs, `NarrowScopes` registrations (with positive/negative scope tests), and `/mcp` tools for Config Hub, CUE Packs, CVE Posture, and Pre-Flight Rules/Runs.
- [ ] 6.2 Add Rust SRQL entities (`in:ncm_cue_packs`, `in:ncm_config_posture`, `in:ncm_preflight_rules`, `in:ncm_preflight_runs`) and catalog metadata.
- [ ] 6.3 Build pure Tailwind v4 `sr-*` Web-NG LiveViews (`<= 500 LOC` per module): Config Hub Global Dashboard, Exception-First Configuration Registry, CUE Pack Manager, CUE Config Gate & Atlas/BMP Impact Analysis, Config-Aware CVE Posture view, Pre-Flight Verification Gate (hard-locked Approve & Deploy + Atlas blast radius + probe diagnostics), and Guided 3-Step External Dependency Rule Wizard.
- [ ] 6.4 Run full Bazel RBE verification (`rust/network-config-downparser`, `go/cmd/serviceradar-cue-eval`, `go/pkg/agent`, `rust/srql`, `rust/telemetry-writer`, `elixir/serviceradar_core`, `elixir/web-ng`) and `openspec validate add-config-hub-cue-ir-and-wasm-preflight --strict`.
