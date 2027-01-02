## Context

ServiceRadar already has a multi-transport NCM foundation across Proposals 2 (`add-chasm-network-configuration-management`), 6 (`add-gnmi-yang-network-config-management`), and 7 (`add-fleet-ncm-snapshots-change-detection-and-diagnostics`):
- `serviceradar-ncm-chasm` native add-on executing Chasm SSH/Telnet FSMs and pure-Go gNMI/YANG RPCs over `record-relay:v1`.
- `rust/network-config-downparser` loaded via Rustler NIF (`ServiceRadar.NetworkConfig.Native`) for canonicalization, stanza decomposition, Myers diff, and compliance checks.
- Durable `AshStateMachine` + `AshOban` + `AshPaperTrail` + `AshCloak` orchestration in `elixir/serviceradar_core`, verbatim CNPG revision backups under `ncm.configs.view` RBAC (scrubbed only in `body_searchable`), unified CNPG credentials (`network_credential_secrets` / `network_credential_rules`), and `rust/telemetry-writer` + RFC 9562 UUIDv7 for telemetry/events.
- Embedded `wazero` (`wasm32-wasi`) Wasm plugin runtime on `serviceradar-agent` with `SecretBroker` (`CredentialBrokerGrant`), strict host/port allowlists, `UploadSignature` ed25519 verification, and the shipped first-party `io.serviceradar.declarative-check-runner`.

This design layers **ServiceRadar Config Hub**, a **2-stage Rust `ConfigNode` AST + CUE IR Vendor Projection Pack** architecture, **Config-Aware CVE Posture**, and **Wasm-Powered 3-Stage Extrinsic Pre-Flight Verification** directly onto those existing primitives without duplicating transport streams, storage tables, or agent runtimes.

## Goals / Non-Goals

- **Goals**:
  - Decouple config syntax parsing (5 universal Rust syntax front-ends emitting `ConfigNode` AST) from vendor semantics (data-only CUE Vendor Projection Packs).
  - Run upstream `cuelang.org/go` natively inside `core-elx` without adding a new Kubernetes Deployment/Pod sidecar container and without risking BEAM stability via CGo/NIFs.
  - Eliminate CVE alert false positives by correlating OS/firmware vulnerabilities with running/intended `#DeviceConfig` IR and `netprobe` reachability.
  - Prevent cross-service configuration outages via 3-Stage Extrinsic Pre-Flight Verification, with Stage 3 active extrinsic service probes executed strictly inside `serviceradar-agent`'s sandboxed `wazero` Wasm plugin runtime.
  - Preserve 100% backward compatibility with existing `network_config_revisions`, `network_config_stanzas`, `serviceradar-ncm-chasm`, `record-relay:v1`, and verbatim backup rollback guarantees.
  - Maintain API-first parity (`HTTP/JSON`, `NarrowScopes`, SRQL, `/mcp`, pure Tailwind v4 `sr-*`) and keep every new production source file `<= ~500 LOC`.
- **Non-Goals**:
  - Rewriting CUE's constraint/lattice unification evaluator in Rust or Elixir.
  - Introducing Python (`chasm-engine` or any Python runtime) into any ServiceRadar control-plane or edge component.
  - Creating parallel NATS streams (`ncm.config.captured`, `ncm.deploy.command`) that bypass `serviceradar-ncm-chasm`, `record-relay:v1`, or `AshStateMachine`/`AshOban`.
  - Scrubbing secrets out of verbatim CNPG config backups (`body` remains exact for safe rollback; only search projections and UI diagnostics are scrubbed/RBAC-gated).
  - Deploying an extra standalone Kubernetes Deployment or Pod sidecar container for CUE evaluation.

## Decisions

### Decision 1: Bundled Static Go `serviceradar-cue-eval` Supervised Inside `core-elx` via OTP `Port` / Local UDS
- **Choice**: Compile a lightweight, static Go helper binary (`go/cmd/serviceradar-cue-eval`) wrapping upstream `cuelang.org/go`, bundle it inside the `core-elx` container image via Bazel, and manage a bounded worker pool (`ServiceRadar.NetworkConfig.CueEvalPool`) from OTP over length-prefixed framed stdio or container-local Unix domain socket (`Port`).
- **Protocol**: Strict bounded JSON/CBOR request-response frames with per-call deadlines (default 5s), max payload size (default 8 MiB), deterministic worker recycling after N evaluations or RSS threshold, and disabled CUE network/filesystem imports (pure in-memory bundle evaluation only).
- **Why**:
  - Uses 100% upstream `cuelang.org/go` (no multi-year Rust CUE rewrite risk).
  - Zero new Kubernetes Deployment, Pod sidecar container, Service, mTLS certificate, or Helm chart sprawl.
  - Sub-millisecond local IPC and automatic 1:1 horizontal scaling with `core-elx` replicas.
  - Total BEAM crash isolation: if an untrusted or malformed CUE pack panics or exceeds memory limits, OTP kills and restarts the single worker process without affecting `core-elx`.
- **Alternatives Considered**:
  - *Clean-room Rust CUE NIF*: Rejected - CUE's lattice/unification semantics are complex and actively evolving; reimplementing them in Rust carries extreme correctness and maintenance risk.
  - *Separate Kubernetes Go sidecar container (`ncm-cue-engine`)*: Rejected - adds an extra OCI image, sidecar lifecycle, probes, and Helm complexity for a purely CPU-bound pure function that only `core-elx` invokes.
  - *Go `GOOS=wasip1 GOARCH=wasm` inside Rustler `wasmtime` NIF*: Rejected - `cuelang.org/go` is reflection- and allocation-heavy, incurring substantial WASI memory/GC overhead compared to a native Go binary with no operational upside over an OTP-supervised local helper.
  - *Embedding inside `datasvc`*: Rejected - couples NCM policy/config gating to `datasvc` availability and introduces network RPC hops.

### Decision 2: 2-Stage Parsing - Universal Rust `ConfigNode` AST + CUE Vendor Projection Packs
- **Choice**: Refactor `rust/network-config-downparser` into 5 reusable syntax front-ends (`indent`, `brace`, `set`, `xml`, `json_ietf`) emitting a uniform `ConfigNode { path, tag, attrs, line_span, children, raw }` AST, while preserving existing `ServiceRadar.NetworkConfig.Native` NIF exports (`parse_config`, `diff_configs`, `evaluate_compliance`, YANG helpers) so existing callers continue functioning identically.
- **CUE Vendor Projection Packs**: Stored in `platform.ncm_cue_packs` and distributable as ed25519-signed `.srpack` Solution Packs (`UploadSignature`). Each pack is pure data (`.cue` files + `manifest.json`) declaring:
  1. `syntax_family`: one of `indent | brace | set | xml | json_ietf`.
  2. `ingest`: deterministic CUE projection mapping `ConfigNode` AST into canonical `#DeviceConfig` IR (interfaces, VRFs, BGP/OSPF/IS-IS, AAA/IdP/RADIUS/TACACS+, NTP/DNS/Syslog, ACLs/Prefix-Lists, management services, TLS/PKI, plus lossless `unmodeled_stanzas` for unmodeled vendor lines).
  3. `constraints`: native CUE security/compliance assertions and CVE exploitability predicates (`#CveRule`).
  4. `render`: egress CUE template producing vendor CLI, XML, or gNMI `JSON_IETF` mutation payloads from `#DeviceConfig` IR.
- **Order-Sensitive Constructs**: ACLs, prefix-lists, route-maps, and firewall policies MUST be modeled as ordered CUE lists (`[...#ACLEntry]`), never unordered structs, so rule ordering is preserved verbatim across ingest, diff, and egress rendering.
- **Why**: Adding a new vendor OS (Aruba AOS-CX, PAN-OS XML, FortiOS, Huawei VRP, VyOS, F5 TMSH, SONiC) becomes a data-only pack update with zero Rust or Elixir recompilation.

### Decision 3: Stage 3 Active Pre-Flight Probes Execute as Sandboxed Wasm Plugins (`wazero`) on `serviceradar-agent`
- **Choice**: Declare ServiceRadar's existing `wazero` (`wasm32-wasi`) Wasm plugin system on `serviceradar-agent` as the canonical runtime for Stage 3 extrinsic pre-flight probes:
  - **Standard Extrinsic Probes (HTTP/OIDC/OAuth2 dry-run token exchange, Vault/OpenBao metadata, TLS/gateway handshake, TCP connect, DNS lookup)**: Compiled into one-shot probe requests targeting the already-shipped, signed `io.serviceradar.declarative-check-runner` Wasm plugin, reusing its `SecretBroker` (`CredentialBrokerGrant`) host credential injection, `httptrace` waterfalls, and strict domain/IP/port allowlists.
  - **Protocol-Specific Extrinsic Probes (RADIUS Access-Request synthetic auth, TACACS+ reachability, NTP stratum/auth)**: Shipped as small, first-party ed25519-signed Wasm plugins (`io.serviceradar.preflight-radius-probe`, `io.serviceradar.preflight-tacacs-probe`, `io.serviceradar.preflight-ntp-probe`) distributed via Solution Packs (`plugin_dependencies`) and subject to the existing staged capability-review workflow.
  - **Custom Enterprise Probes**: Operators can upload custom Wasm probes via the existing Wasm Plugin Registry (`plugins.approve` capability review + `UploadSignature`) without ever deploying native code to edge agents.
  - **Device-Sourced VRF Probes**: Checks that must originate inside a managed device's VRF (e.g., `ping vrf`, `test aaa`) remain on `serviceradar-ncm-chasm` read-only diagnostics.
- **One-Shot Pre-Flight Dispatch**: Extend `serviceradar-agent`'s Wasm runner with an on-demand, correlation-ID-tagged one-shot execution trigger (reusing the same `wazero` sandbox, memory/CPU caps, capability allowlists, and `SecretBroker` enforcement as scheduled plugins) so Impact Review and Final Pre-Commit Gate probes return bounded results within seconds without waiting for a periodic polling tick.
- **Read-Only Guarantee**: Pre-flight probe manifests MUST declare `probe_mode: "read_only"` and only request allowlisted read-only host capabilities (`http_request`, `http_request_batch`, `tcp_connect`, `tls_handshake`, `dns_lookup`, `udp_probe`); mutating host capabilities are rejected by admission control.

### Decision 4: TOCTOU-Safe Dual-Run Pre-Flight Gate Integrated into `AshStateMachine`
- **Choice**: Extend the NCM change execution workflow (`AshStateMachine` + `AshOban`) with explicit pre-flight states:
  - `impact_review`: runs CUE unification (Stage 1), Atlas/CNPG/StarRocks graph & telemetry check (Stage 2), and Wasm edge probes (Stage 3), persisting a `ncm_preflight_runs` record (`phase: :impact_review`).
  - `pre_commit_gate`: immediately before dispatching the device mutation to `serviceradar-ncm-chasm`, re-runs Stage 1-3 if the previous run is older than the configurable freshness TTL (default `300s`) or if external inputs/target revision changed (`phase: :pre_commit_gate`), closing the TOCTOU window.
  - **Hard Lock**: Any `critical` Stage 2 or Stage 3 failure hard-locks the **Approve & Deploy** transition. Break-glass override requires an explicit RBAC permission (`ncm.preflight.override`), a mandatory written justification, and an immutable `AshPaperTrail` + OCSF audit event.

### Decision 5: Config-Aware CVE Correlation (Tier 1 / 2 / 3)
- **Choice**: Combine three canonical ServiceRadar data sources inside CNPG + CUE:
  - **Tier 1 (OS/Firmware Match)**: Existing `endpoint_vulnerability_assessments` / `OcsfDevice` OS & firmware version facts.
  - **Tier 2 (Semantic Config Feature Gate)**: CUE `#CveRule` predicates evaluated against the device's latest `#DeviceConfig` IR (e.g., `cve.feature_predicate` checks whether `services.http_server.enabled == true` or `routing.bgp.graceful_restart == true`, respecting implicit-default capture completeness).
  - **Tier 3 (Network Reachability / Exposure)**: Live `netprobe` open-port observations and ACL/interface exposure checks from `#DeviceConfig` IR.
- **Posture Classification**: Each `(device_uid, cve_id)` row in `platform.ncm_cve_config_posture` resolves to `:actively_exploitable`, `:mitigated_by_config`, `:exposure_blocked`, or `:unverified_partial` (with explicit `evidence_json` citing the exact `ConfigNode` line span, IR path, and `netprobe` port).

### Decision 6: Storage, Telemetry, and Pipeline Reuse
- **Database**: All new CNPG tables (`ncm_cue_packs`, `ncm_device_ir_snapshots`, `ncm_cve_config_posture`, `ncm_preflight_rules`, `ncm_preflight_runs`, `ncm_preflight_probe_results`) use RFC 9562 `uuidv7()` primary keys and reference `ocsf_devices(uid)` / `network_config_revisions(id)` cleanly.
- **Verbatim Backups and IR Snapshots**: Unchanged - `network_config_revisions.body` and `ncm_device_ir_snapshots` (`ir_json` and verbatim `unmodeled_stanzas`) are RBAC-gated behind `ncm.configs.view` (with search projections scrubbed by CNPG's `platform.ncm_scrub_searchable/2`). Modeled `#DeviceConfig` secret fields represent posture via `#SecretMeta` (`present`, `format`, `sha256_prefix`) by CUE schema design.
- **Telemetry & Events**: All posture transitions, drift signals, and pre-flight audit/metric records flow through NATS JetStream and `rust/telemetry-writer` with deterministic RFC 9562 UUIDv7 event IDs (zero legacy Elixir `EventWriter` processors).

## Risks / Trade-offs

- **Risk: Pathological or infinite-looping CUE pack stalling `core-elx` evaluations**
  - *Mitigation*: `serviceradar-cue-eval` runs out-of-process under OTP `Port`/local UDS supervision with strict per-request context deadlines, max heap limits (`GOMEMLIMIT`), max AST payload caps, disabled filesystem/network CUE loaders, and worker pool isolation.
- **Risk: Lossy IR projection causing unintended config removal on egress push**
  - *Mitigation*: Lossless `unmodeled_stanzas` escape hatch + ordered list modeling for ACLs/prefix-lists + mandatory pre-commit Myers/semantic diff preview against observed verbatim running config before any mutation is approved.
- **Risk: Secret exposure from `#DeviceConfig` IR snapshots or Pre-Flight probe diagnostics**
  - *Mitigation*: `ncm_device_ir_snapshots` (`ir_json` and verbatim `unmodeled_stanzas`) is RBAC-gated behind `ncm.configs.view` (matching `network_config_revisions`), modeled secret fields in `#DeviceConfig` IR use `#SecretMeta` (`present`, `format`, `sha256_prefix`) by CUE schema design, and search projections remain scrubbed by CNPG's `platform.ncm_scrub_searchable/2`. Stage 3 Wasm probes receive credentials exclusively via `SecretBroker` host injection (never in plugin config or logs) and strip response tokens before returning diagnostics.
- **Risk: False "Mitigated by Config" on devices where an insecure feature is enabled by vendor implicit default**
  - *Mitigation*: `#CveRule` predicates explicitly declare `requires_implicit_defaults: true` when applicable; if the latest backup was captured without `show running-config all` (or equivalent), posture resolves to `:unverified_partial` rather than falsely claiming `:mitigated_by_config`.
- **Risk: Large UI and domain surface causing oversized modules**
  - *Mitigation*: Enforce `<= ~500 LOC` per new production file across Rust, Go, and Elixir by splitting syntax front-ends, CUE pool/protocol, CVE posture engine, 3-stage pre-flight stages, and Config Hub LiveView components along clean ownership boundaries.

## Migration Plan

1. **Phase 1 (Parser & Bundled CUE Runtime)**: Add universal `ConfigNode` AST front-ends to `rust/network-config-downparser` (preserving existing NIF API), build `go/cmd/serviceradar-cue-eval` + Bazel packaging inside `core-elx`, and add `CueEvalPool` + `ncm_cue_packs` / `ncm_device_ir_snapshots` migrations and initial 8 Vendor Projection Packs.
2. **Phase 2 (Config Hub UI & APIs)**: Build Config Hub Global Dashboard, Exception-First Configuration Registry, CUE Pack Manager, and CUE Config Gate + Atlas/BMP Impact Analysis with full HTTP/JSON, SRQL, `NarrowScopes`, and `/mcp` parity.
3. **Phase 3 (Config-Aware CVE & Security Posture)**: Add `ncm_cve_config_posture`, Tier 1/2/3 correlation worker, hygiene rules, implicit-default capture support, and one-click Config Gate hardening flows.
4. **Phase 4 (Wasm-Powered 3-Stage Extrinsic Pre-Flight)**: Add one-shot Wasm pre-flight dispatch to `serviceradar-agent`, first-party signed protocol Wasm probes (RADIUS/TACACS+/NTP) + `declarative-check-runner` pre-flight compiler, Stage 1/2/3 orchestrator with TOCTOU dual-run gate, Pre-Flight Verification Gate UI, and Guided 3-Step External Dependency Rule Wizard.
5. **Rollback**: Additive migrations and feature-flagged CUE IR/Pre-Flight hooks; disabling CUE projection or pre-flight gating falls back cleanly to Proposals 2, 6, and 7 workflows without losing stored revisions, stanzas, or credentials.

## Open Questions

- None blocking; CUE runtime hosting (bundled static Go helper inside `core-elx` via OTP `Port`/local UDS) and Stage 3 Wasm plugin runtime (`wazero` on `serviceradar-agent`) are approved.
