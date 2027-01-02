## ADDED Requirements

### Requirement: Universal Syntax Front-Ends and Canonical ConfigNode AST
`rust/network-config-downparser` SHALL provide five universal syntax front-ends (`indent`, `brace`, `set`, `xml`, and `json_ietf`) that parse raw device configurations into a single canonical `ConfigNode` AST (`path`, `tag`, `attrs`, `line_span`, `children`, `raw`) with bounded recursion and payload limits, while keeping all existing `ServiceRadar.NetworkConfig.Native` NIF exports backward compatible.

#### Scenario: Five syntax families normalize into uniform ConfigNode AST
- **GIVEN** synthetic configurations across Cisco IOS (`indent`), Juniper Junos (`brace` and `set`), Palo Alto PAN-OS (`xml`), and OpenConfig gNMI (`json_ietf`)
- **WHEN** `ServiceRadar.NetworkConfig.Native.parse_to_ast/2` parses each configuration with its declared syntax family
- **THEN** every parse produces a deterministic `ConfigNode` tree preserving source `line_span` and `raw` text without vendor-specific Rust parser forks
- **AND** existing `parse_config`, `diff_configs`, and `evaluate_compliance` NIF calls continue passing unchanged

#### Scenario: Implicit-default capture records completeness provenance
- **GIVEN** an NCM backup profile configured with `capture_implicit_defaults: true` targeting a Cisco IOS-XE device
- **WHEN** `serviceradar-ncm-chasm` executes the backup capture
- **THEN** the driver issues the vendor implicit-default capture command (such as `show running-config all`) and stores `includes_implicit_defaults: true` on the resulting revision

### Requirement: Bundled Go CUE Evaluator Supervised Inside Core Without Extra Cluster Sidecars
The control plane MUST execute CUE lattice unification, Vendor Projection Pack transforms, compliance predicates, and egress rendering using upstream `cuelang.org/go` packaged as a static Go helper binary (`serviceradar-cue-eval`) bundled inside the `core-elx` container image and supervised by a bounded OTP `Port`/local-UDS worker pool (`ServiceRadar.NetworkConfig.CueEvalPool`), with zero standalone Kubernetes sidecar containers, zero Python runtimes, and strict in-memory evaluation sandboxing.

#### Scenario: Pathological CUE pack triggers worker timeout without crashing core-elx
- **GIVEN** a running `ServiceRadar.NetworkConfig.CueEvalPool` with a 5-second per-evaluation deadline and disabled disk/network loaders
- **WHEN** a malformed or non-terminating CUE expression is submitted for evaluation
- **THEN** the pool terminates and restarts only the timed-out Go worker process, returns a bounded `{:error, :cue_eval_timeout}` result, and `core-elx` continues serving all other requests without BEAM disruption

#### Scenario: CUE evaluation rejects external filesystem and network imports
- **GIVEN** a CUE pack attempting to reference a host filesystem path or remote module registry during evaluation
- **WHEN** `serviceradar-cue-eval` evaluates the bundle
- **THEN** the evaluator rejects the import deterministically before evaluation and never opens external filesystem paths or network sockets

### Requirement: Data-Only CUE Vendor Projection Packs and Lossless DeviceConfig IR
The system SHALL manage declarative, data-only CUE Vendor Projection Packs (`platform.ncm_cue_packs`, RFC 9562 `uuidv7()` PKs, ed25519 `UploadSignature` verification for `.srpack` distribution) that project `ConfigNode` ASTs into canonical `#DeviceConfig` IR snapshots (`platform.ncm_device_ir_snapshots`), preserve unmodeled syntax verbatim in `unmodeled_stanzas`, model order-sensitive constructs (ACLs, prefix-lists, route-maps, firewall policies) as ordered lists, gate `ncm_device_ir_snapshots` (`ir_json` and verbatim `unmodeled_stanzas`) behind `ncm.configs.view` RBAC matching `network_config_revisions` (while modeled `#DeviceConfig` secret fields represent posture via `#SecretMeta` by CUE schema design and search projections remain scrubbed by CNPG's `platform.ncm_scrub_searchable/2`), and render desired IR back to vendor CLI/XML/gNMI payloads routed through the existing `serviceradar-ncm-chasm` + `AshStateMachine`/`AshOban` orchestrator.

#### Scenario: Onboarding a new vendor requires only a data-only CUE pack
- **GIVEN** an ed25519-signed `.srpack` CUE Vendor Projection Pack targeting `xml` or `indent` syntax for a newly added network OS
- **WHEN** an operator uploads and activates the pack via the Config Hub API or UI
- **THEN** subsequent captures project into canonical `#DeviceConfig` IR and evaluate shared compliance/CVE rules without modifying or recompiling Rust or Elixir code

#### Scenario: Ordered ACLs and unmodeled stanzas survive IR round-trip without silent loss
- **GIVEN** a synthetic router configuration containing an ordered 10-entry ACL and a vendor-specific telemetry stanza outside the canonical `#DeviceConfig` schema
- **WHEN** the configuration is projected into `#DeviceConfig` IR and rendered back for a non-ACL interface change
- **THEN** ACL entries remain strictly ordered in `[...#ACLEntry]`
- **AND** the unmodeled stanza is preserved in `unmodeled_stanzas` and is not deleted in the rendered diff

#### Scenario: Modeled secret fields use #SecretMeta while unmodeled stanzas stay verbatim under RBAC
- **GIVEN** a synthetic device backup containing an SNMPv3 auth password and RADIUS shared secret
- **WHEN** the backup is stored verbatim in `network_config_revisions.body` and projected into `platform.ncm_device_ir_snapshots`
- **THEN** `network_config_revisions.body` and `platform.ncm_device_ir_snapshots` (`ir_json` and verbatim `unmodeled_stanzas`) are RBAC-gated behind `ncm.configs.view`
- **AND** modeled `#DeviceConfig` secret fields represent posture via `#SecretMeta` (`present`, `format`, `sha256_prefix`) by CUE schema design
- **AND** search projections remain scrubbed by CNPG's `platform.ncm_scrub_searchable/2`

### Requirement: ServiceRadar Config Hub Global Dashboard, Exception-First Registry, and CUE Config Gate
The system SHALL expose a unified ServiceRadar Config Hub control plane (API-first HTTP/JSON, `NarrowScopes`, SRQL, `/mcp`, and pure Tailwind v4 `sr-*` LiveView UI) providing a Global Dashboard unifying Proposals 2, 6, and 7 metrics, an Exception-First Configuration Registry hiding healthy devices by default, and a CUE Config Gate combining lattice unification, Dgraph Atlas blast-radius impact analysis, live routing/BMP cross-checks, and dry-run vendor diffs prior to rollout approval.

#### Scenario: Exception-First Configuration Registry surfaces actionable fleet failures first
- **GIVEN** a fleet where 980 devices are in sync and 20 devices have `Out of Sync`, `Unreachable`, `Policy Alert`, or `Backup Pending` states
- **WHEN** an operator loads the Config Hub Configuration Registry with default filters
- **THEN** the registry hides the 980 healthy devices by default and displays the 20 exception rows with one-click contextual actions (`Reconcile`, `Retry Sync`, `Auto-Fix`, `Credentials`, `View Diff`)

#### Scenario: CUE Config Gate cross-checks proposed change against Atlas and routing state
- **GIVEN** a proposed BGP or interface IR change targeting a core router
- **WHEN** the operator opens Config Gate Impact Review
- **THEN** the system computes the CUE semantic diff, renders the target vendor CLI/XML/gNMI preview, and displays affected downstream links and active BGP/IGP neighbors queried from Dgraph Atlas and live routing tables

### Requirement: Config-Aware Security Hygiene and Zero-False-Positive CVE Correlation
The system SHALL correlate CNPG OS/firmware vulnerability assessments (`endpoint_vulnerability_assessments`), `#DeviceConfig` IR `#CveRule` predicates, and `netprobe` open-port reachability into `platform.ncm_cve_config_posture` (`uuidv7()` PKs) to classify candidate CVEs as `:actively_exploitable`, `:mitigated_by_config`, `:exposure_blocked`, or `:unverified_partial`, and SHALL evaluate CUE security hygiene rules with one-click Config Gate hardening remediation.

#### Scenario: Vulnerable OS with disabled feature is classified as Mitigated by Config
- **GIVEN** a device running an OS version matched to a critical HTTP server CVE
- **AND** its latest `#DeviceConfig` IR shows `services.http_server.enabled == false` (captured with implicit defaults when required by the rule)
- **WHEN** the Config-Aware CVE Posture correlator evaluates the device
- **THEN** the posture record is classified as `:mitigated_by_config` with line-span evidence rather than raising an actively exploitable critical alert

#### Scenario: Missing implicit-default capture prevents false mitigation claim
- **GIVEN** a `#CveRule` declaring `requires_implicit_defaults: true` for a feature enabled by default on a vendor OS
- **AND** the device's latest revision was captured with `includes_implicit_defaults: false`
- **WHEN** the correlator evaluates the device
- **THEN** the posture resolves to `:unverified_partial` and recommends enabling implicit-default capture rather than reporting `:mitigated_by_config`

#### Scenario: Config hygiene blunder offers one-click hardening via Config Gate
- **GIVEN** a router configuration containing `transport input telnet` or Cisco Type 7 weak password encoding
- **WHEN** CUE security hygiene evaluation runs on ingest
- **THEN** the system flags a `Policy Alert` in the Exception-First Registry and offers a one-click hardening proposal that enters Config Gate and Extrinsic Pre-Flight before mutating the device

### Requirement: Three-Stage Extrinsic Pre-Flight Verification with Wasm Probes and TOCTOU Dual-Run Gate
The system SHALL guard configuration mutations with a 3-Stage Extrinsic Pre-Flight Verification pipeline (`platform.ncm_preflight_rules`, `platform.ncm_preflight_runs`, `platform.ncm_preflight_probe_results`, `uuidv7()` PKs) comprising Stage 1 CUE semantic `#ExternalDependency` diff triggering, Stage 2 Dgraph Atlas/CNPG/StarRocks graph and telemetry checks, and Stage 3 vantage-point read-only active probes executed as sandboxed ServiceRadar Wasm plugins (`wazero` on `serviceradar-agent`, with native `serviceradar-ncm-chasm` read-only diagnostics reserved strictly for device-sourced VRF checks), enforced with a TOCTOU dual-run gate (`impact_review` and `pre_commit_gate`) and a Guided 3-Step External Dependency Rule Wizard.

#### Scenario: Cosmetic configuration edit bypasses external probes in Stage 1
- **GIVEN** a proposed change that modifies only interface descriptions or banner comments
- **WHEN** Stage 1 CUE semantic diff runs
- **THEN** the emitted `#ExternalDependency` manifest is empty and Stage 2/Stage 3 extrinsic probes are skipped cleanly with status `:not_required`

#### Scenario: Critical Wasm pre-flight failure hard-locks rollout approval
- **GIVEN** a proposed IdP/OIDC or RADIUS configuration change whose Stage 1 manifest triggers a vantage-point `declarative-check-runner` or signed RADIUS Wasm probe on `serviceradar-agent`
- **WHEN** the edge Wasm probe fails due to an invalid OIDC secret or unreachable RADIUS endpoint
- **THEN** the Pre-Flight Verification Gate hard-locks the **Approve & Deploy** action, displays the Atlas blast-radius graph alongside sanitized probe diagnostics and remediation steps, and permits override only via explicit `ncm.preflight.override` RBAC with mandatory written justification and immutable audit logging

#### Scenario: TOCTOU re-verification catches stale pre-flight before device mutation
- **GIVEN** a change that passed `impact_review` pre-flight 15 minutes earlier (exceeding the 300-second freshness TTL)
- **WHEN** the operator triggers final deployment
- **THEN** `AshStateMachine` executes a `pre_commit_gate` Stage 1–3 re-check before dispatching to `serviceradar-ncm-chasm` and aborts dispatch if any critical dependency has degraded in the interim

#### Scenario: Guided 3-Step External Dependency Rule Wizard validates rule live before activation
- **GIVEN** an operator authoring a new external dependency rule in the 3-step wizard (Scope & Trigger -> Wasm Probe & `CredentialBrokerGrant` Binding -> Edge Dry-Run Test & Review)
- **WHEN** the operator runs Step 3 live edge dry-run test against a selected vantage-point agent
- **THEN** the system dispatches a one-shot read-only Wasm probe, displays sanitized `httptrace`/probe diagnostics, and compiles the validated `#PreflightContract` into `platform.ncm_preflight_rules`

### Requirement: Config Hub Telemetry, SRQL Entities, NarrowScopes, and MCP Parity
All Config Hub posture transitions, drift signals, and pre-flight metrics/events MUST flow through NATS JetStream and `rust/telemetry-writer` with deterministic RFC 9562 UUIDv7 event IDs (never legacy Elixir `EventWriter`), and all Config Hub resources MUST be exposed through authenticated RBAC-protected HTTP/JSON APIs, `NarrowScopes`, `/mcp` tools, and Rust SRQL entities (`in:ncm_cue_packs`, `in:ncm_config_posture`, `in:ncm_preflight_rules`, `in:ncm_preflight_runs`).

#### Scenario: Pre-flight and CVE posture events use rust/telemetry-writer and UUIDv7
- **GIVEN** a completed Stage 3 pre-flight verification run and a CVE posture transition
- **WHEN** the control plane publishes the resulting OCSF and metric payloads to NATS JetStream
- **THEN** each event carries a deterministic RFC 9562 UUIDv7 `"id"` and is persisted by `rust/telemetry-writer` into the active telemetry backend without adding any legacy Elixir `EventWriter` consumer

#### Scenario: SRQL and NarrowScopes enforce RBAC on Config Hub queries and mutations
- **GIVEN** a narrow-scoped API/CLI/MCP client token lacking `ncm.preflight.override` or `ncm.cue_packs.manage`
- **WHEN** the client queries `in:ncm_config_posture` (authorized) and attempts to activate a CUE pack or issue a break-glass override (unauthorized)
- **THEN** the authorized read succeeds with projected posture rows while the unauthorized mutations return `403 Forbidden`
