# Change: Add ServiceRadar Config Hub, CUE IR Vendor Projection Packs, Config-Aware CVE Posture, and Wasm-Powered Extrinsic Pre-Flight Verification

## Why

Proposals 2 (`add-chasm-network-configuration-management`), 6 (`add-gnmi-yang-network-config-management`), and 7 (`add-fleet-ncm-snapshots-change-detection-and-diagnostics`) establish ServiceRadar's multi-transport SSH/Telnet/gNMI collection and mutation engine, verbatim CNPG revision storage, durable `AshStateMachine`/`AshOban` orchestration, fleet-scale snapshots, Zen syslog change detection, diagnostics, and Software Levels compliance. However, three structural challenges remain as operators scale across heterogeneous multi-vendor fleets:

1. **Vendor onboarding bottleneck**: Encoding vendor semantics directly in Rust or Elixir parsers forces a code change and release cycle for every new network OS (Aruba AOS-CX, PAN-OS XML, FortiOS, Junos XML, Huawei VRP, VyOS, F5 TMSH, SONiC).
2. **Alert fatigue and blind spots in config security**: Traditional CVE scanners match only OS/firmware versions, flooding operators with false positives for CVEs whose vulnerable features are disabled in running configuration, while missing simple configuration blunders (e.g., `no login`, Telnet, Cisco Type 7 passwords, or insecure implicit defaults).
3. **Extrinsic cross-service outages**: Local syntax validation and single-device dry-runs cannot catch a configuration change whose external dependencies are broken or mismatched (e.g., an IdP OAuth2/OIDC secret mismatch, broken Vault endpoint, unreachable RADIUS/TACACS+ server, or TLS certificate mismatch at the edge vantage point).

This proposal introduces **ServiceRadar Config Hub**: decoupling syntax parsing from vendor semantics via 5 universal Rust syntax front-ends (`ConfigNode` AST) and data-only **CUE Vendor Projection Packs** evaluated by a bundled static Go helper (`serviceradar-cue-eval` supervised inside `core-elx` over OTP `Port`/local UDS, avoiding extra Kubernetes sidecar containers and avoiding a risky clean-room Rust CUE rewrite), adding **Config-Aware Zero-False-Positive CVE Posture**, and introducing **3-Stage Extrinsic Pre-Flight Verification** whose Stage 3 active read-only edge probes execute as sandboxed **ServiceRadar Wasm plugins (`wazero`)** on `serviceradar-agent`.

## What Changes

- **2-Stage Decoupled Parsing (`ConfigNode` AST in `rust/network-config-downparser`)**:
  - Refactor `rust/network-config-downparser` to expose 5 universal syntax front-ends (`indent`, `brace`, `set`, `xml`, `json_ietf`) emitting a single canonical `ConfigNode` AST (`path`, `tag`, `attrs`, `line_span`, `children`, `raw`), while keeping `ServiceRadar.NetworkConfig.Native`, Myers diff, and existing CNPG stanza tables 100% backward compatible.
  - Add opt-in implicit-default capture support (e.g., `show running-config all` where supported by vendor profile) so implicit insecure defaults are surfaced to CUE security and CVE posture rules.
- **Bundled Go CUE Evaluator (`serviceradar-cue-eval`) & Data-Only CUE Vendor Projection Packs**:
  - Build a static Go binary (`serviceradar-cue-eval` wrapping upstream `cuelang.org/go`) bundled inside the `core-elx` container image and supervised by a bounded OTP worker pool (`ServiceRadar.NetworkConfig.CueEvalPool`) over length-prefixed stdio or container-local Unix domain socket (`Port`). This requires zero additional Kubernetes Deployments, Pod sidecar containers, Services, or Helm sidecar configs, introduces zero BEAM/CGo crash risk, and eliminates Python from the stack.
  - Support declarative, data-only **CUE Vendor Projection Packs** (stored in `platform.ncm_cue_packs` with RFC 9562 `uuidv7()` PKs and distributable as ed25519-signed `.srpack` Solution Packs via `UploadSignature`) defining:
    - Ingest projections from `ConfigNode` AST into canonical `#DeviceConfig` IR with a lossless `unmodeled_stanzas` escape hatch and ordered list modeling (`[...#ACLEntry]`, `[...#PrefixListEntry]`).
    - Lattice unification of desired intent vs observed IR to emit semantic drift and typed `#ExternalDependency` manifests.
    - Native CUE compliance and security hardening constraints.
    - Egress renderers compiling `#DeviceConfig` IR into vendor CLI, XML, or gNMI `JSON_IETF` payloads dispatched through the existing `serviceradar-ncm-chasm` add-on and `AshStateMachine`/`AshOban` orchestrator (no duplicate NATS command/capture pipelines).
  - Ship first-party Vendor Projection Packs for Cisco IOS/IOS-XE, Cisco NX-OS, Arista EOS, Juniper Junos (XML & set), Palo Alto PAN-OS (XML), Aruba AOS-CX, FortiOS, and OpenConfig gNMI.
- **ServiceRadar Config Hub & Exception-First Configuration Registry**:
  - Add the **Config Hub Global Dashboard** (Fleet Sync Health, 24h Planned vs Unplanned Drift, Backup Coverage, Policy Compliance, 7-day trend, active AshOban rollouts, regional/site health bars, recent activity feed) unifying Proposals 2, 6, and 7 (snapshots, startup-vs-running drift, Zen change detection, diagnostics, Software Levels).
  - Add the **Exception-First Configuration Registry** hiding healthy/in-sync devices by default and surfacing `Out of Sync`, `Unreachable`, `Policy Alert`, and `Backup Pending` items with one-click `Reconcile`, `Retry Sync`, `Auto-Fix`, `Credentials`, and `View Diff` actions.
  - Add **CUE Config Gate & Fleet Impact Analysis** combining lattice unification, Dgraph Atlas topology blast radius, live routing/BMP state (Proposal 4), dry-run vendor diffs, and RBAC-gated approval.
- **Config-Aware Security & Zero-False-Positive CVE Correlation**:
  - Persist semantic IR summaries (`platform.ncm_device_ir_snapshots`) and CVE posture evaluations (`platform.ncm_cve_config_posture`, `uuidv7()` PKs) correlating CNPG OS/firmware inventory (`endpoint_vulnerability_assessments`) + `netprobe` open-port/service observations + `#DeviceConfig` CUE IR to separate **Actively Exploitable CVEs** from **Mitigated by Config** noise and **Unverified/Partial** states.
  - Ship CUE security hygiene rules detecting insecure configuration blunders (`no login`, Telnet, Cisco Type 7 / weak hashes, factory default credentials, unauthenticated HTTP/SNMP write) with one-click remediation routed through Config Gate + Extrinsic Pre-Flight.
- **3-Stage Extrinsic Pre-Flight Verification Powered by Wasm Plugins (`wazero`)**:
  - **Stage 1 (Semantic Diff Trigger)**: CUE evaluation emits a typed `#ExternalDependency` manifest (`idp_credential`, `gateway_tls`, `radius_auth`, `tacacs_auth`, `vault_secret`, `bgp_peer`, `dns_ntp`, `http_api`); cosmetic/comment-only edits produce an empty manifest and skip external probes automatically.
  - **Stage 2 (Graph & Telemetry Resolution)**: Evaluates dependency blast radius and symmetry across Dgraph Atlas, CNPG inventory, and StarRocks NetFlow/`netprobe` telemetry.
  - **Stage 3 (Vantage-Point Active Read-Only Probes via Wasm Plugins)**:
    - Execute extrinsic service probes inside `serviceradar-agent`'s sandboxed **`wazero` (`wasm32-wasi`) Wasm plugin runtime**, reusing the signed first-party `io.serviceradar.declarative-check-runner` (HTTP/OIDC dry-run token exchange, Vault metadata, TLS/gateway handshake, TCP, DNS via `SecretBroker` credential injection and strict host/port allowlists) plus curated signed protocol Wasm probe plugins (RADIUS, TACACS+, NTP) and capability-reviewed operator custom Wasm plugins.
    - Reserve native `serviceradar-ncm-chasm` read-only diagnostics strictly for device-sourced VRF checks (`ping vrf`, `test aaa`) that must originate inside a managed device's VRF.
  - **TOCTOU Dual-Run Pre-Flight Gate**: Execute pre-flight once during Impact Review and re-verify at the Final Pre-Commit Gate before `AshStateMachine` releases device mutation; critical failures hard-lock **Approve & Deploy** (with optional RBAC-audited break-glass override only when policy permits) and pair the Atlas blast-radius view with sanitized probe diagnostics and remediation guidance.
  - **Guided 3-Step External Dependency Rule Wizard**: Scope & Semantic Trigger -> Dependencies & Wasm Probe Binding -> Live Edge Dry-Run Test & Review compiling a versioned `#PreflightContract` CUE rule (`platform.ncm_preflight_rules`).
- **API-First, SRQL, `NarrowScopes`, `/mcp`, Telemetry Pipeline, and Size Discipline**:
  - Expose authenticated RBAC-protected HTTP/JSON APIs, `NarrowScopes` registrations, `/mcp` tools, SRQL entities (`in:ncm_cue_packs`, `in:ncm_config_posture`, `in:ncm_preflight_rules`, `in:ncm_preflight_runs`), and pure Tailwind v4 `sr-*` LiveView components.
  - Route all Config Hub posture, drift, and pre-flight metrics/events through NATS JetStream and `rust/telemetry-writer` with deterministic RFC 9562 UUIDv7 event IDs (never legacy Elixir `EventWriter`).
  - Keep verbatim config `body` protected under `ncm.configs.view` RBAC with secret scrubbing on search projections only, and keep every new production source file `<= ~500 LOC`.

## Impact

- Affected specs:
  - `network-config-management` (ADDED requirements; additive on Proposals 2, 6, and 7)
  - `wasm-plugin-system` (ADDED requirements for on-demand one-shot pre-flight probe dispatch and read-only probe enforcement)
- Affected code:
  - `rust/network-config-downparser/` (5 universal syntax front-ends + canonical `ConfigNode` AST + backward-compatible NIF exports)
  - `go/cmd/serviceradar-cue-eval/` (bundled static Go `cuelang.org/go` evaluator helper, Bazel target bundled into `core-elx` image)
  - `go/pkg/agent/` & `pkg/wasm/` (one-shot on-demand Wasm pre-flight probe execution mode + signed protocol Wasm probes for RADIUS/TACACS+/NTP alongside `declarative-check-runner`)
  - `elixir/serviceradar_core/lib/serviceradar/network_config/` (`CueEvalPool` OTP `Port`/UDS supervisor, CUE Pack manager, IR projection & lattice drift service, Config-Aware CVE Posture engine, 3-Stage Extrinsic Pre-Flight orchestrator integrated with `AshStateMachine`/`AshOban`)
  - `elixir/serviceradar_core/priv/repo/migrations/` (`ncm_cue_packs`, `ncm_device_ir_snapshots`, `ncm_cve_config_posture`, `ncm_preflight_rules`, `ncm_preflight_runs`, `ncm_preflight_probe_results` with `uuidv7()` PKs)
  - `rust/srql/src/query/` (`ncm_cue_packs.rs`, `ncm_config_posture.rs`, `ncm_preflight_rules.rs`, `ncm_preflight_runs.rs`)
  - `rust/telemetry-writer/` (Config Hub posture & pre-flight OCSF/metric ingestion — zero Elixir `EventWriter`)
  - `elixir/web-ng/lib/serviceradar_web_ng_web/` (Config Hub Global Dashboard, Exception-First Registry, CUE Pack Manager, Config-Aware CVE Posture view, Pre-Flight Verification Gate, 3-Step External Dependency Rule Wizard, HTTP/JSON controllers, `NarrowScopes`, `/mcp` tools)
