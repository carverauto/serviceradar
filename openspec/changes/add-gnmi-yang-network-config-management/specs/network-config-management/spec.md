## ADDED Requirements

### Requirement: Unified Multi-Transport Profile, Credential Purpose, and Verbatim Revision Schema
The system SHALL extend `platform.network_config_profiles.transport` to accept `ssh`, `telnet`, `gnmi`, and `auto`, storing gNMI settings (`gnmi_encoding` restricted to `json_ietf`, `gnmi_origin`, `gnmi_paths`, `gnmi_tls_mode` restricted to verified `mtls` or `tls`, `gnmi_port`, `gnmi_server_name`, and `gnmi_write_enabled`) on the profile and using only unified CNPG credentials from `platform.network_credential_secrets` and `platform.network_credential_rules`.
The system SHALL add `gnmi_config` as a dedicated purpose in `ServiceRadar.Credentials.NativeDescriptors.gnmi/0` alongside `gnmi_subscribe`; NCM gNMI operations MUST resolve credentials only from `gnmi_config` bindings (never reusing `gnmi_subscribe` telemetry-only rules).
The system SHALL extend `platform.network_config_revisions` with `config_format` (`cli_text`, `yang_json_ietf`), nullable `transport_used` (`ssh`, `telnet`, `gnmi`, or `NULL` for historical rows with unknown provenance), `yang_models` (`jsonb` array of `{name, organization, version}`), `scope_paths` (`jsonb` array of `{origin, path}`), and `config_kind` (`running`, `startup`, `scoped_gnmi`), keeping `body` verbatim and gated by `ncm.configs.view` RBAC.
The system SHALL extend `platform.network_config_captures` with nullable `transport_used` (`ssh`, `telnet`, `gnmi`, or `NULL`) and `config_format` (`cli_text`, `yang_json_ietf`) so each chronological capture records its own transport provenance even when reusing a content-addressed revision.
The system SHALL extend `platform.network_config_stanzas` with nullable `yang_path` and `config_format` (`cli_text`, `yang_json_ietf`) so CLI stanzas and YANG subtrees share one storage, BM25/trigram/SRQL search, and compliance surface.
Because gNMI `CapabilityResponse` reports only `supported_models`, `supported_encodings`, and `gNMI_version` with no writability indicator, `'auto'` transport selection MUST combine verified `CapabilityResponse` evidence (`JSON_IETF` and matching models), a `gnmi_config` credential rule, and independent control-plane configuration eligibility (`read_verified` for reads; `write_enabled` for writes), falling back to Chasm `'ssh'` when eligibility is unknown.

#### Scenario: Auto transport selects gNMI when capabilities, gnmi_config credential, and config eligibility are verified
- **GIVEN** an NCM profile with `transport: "auto"` targeting device `sr:leaf-01` (`192.0.2.10`) whose DPI metadata includes `gnmi.candidate`, whose verified gNMI `CapabilityResponse` advertises `JSON_IETF` and matching OpenConfig modules, which matches a CNPG `gnmi` credential rule with purpose `gnmi_config`, and whose control-plane config eligibility is `read_verified`
- **WHEN** a backup resolves transport for `sr:leaf-01`
- **THEN** Core selects `transport_used: "gnmi"` and captures a verbatim revision and capture event with `config_format: "yang_json_ietf"`, `transport_used: "gnmi"`, and populated `yang_models`

#### Scenario: Telemetry-only gnmi_subscribe rule or unverified write eligibility does not authorize gNMI NCM dispatch
- **GIVEN** a device `sr:leaf-03` (`192.0.2.12`) whose verified `CapabilityResponse` advertises `JSON_IETF` and OpenConfig modules but which matches only a `gnmi_subscribe` telemetry credential rule (or lacks `gnmi_write_enabled` for a `gnmi_set` write)
- **WHEN** an `'auto'` backup or `'dual'` script resolves transport for `sr:leaf-03`
- **THEN** Core MUST NOT select `'gnmi'` from `CapabilityResponse` alone and falls back to Chasm `'ssh'` if an SSH credential rule matches (or fails with `no_matching_gnmi_config_credential` / `gnmi_write_not_eligible` when `transport: "gnmi"` is explicit)

#### Scenario: Explicit gNMI transport fails fast without silently downgrading to SSH
- **GIVEN** an NCM profile with `transport: "gnmi"` targeting `sr:leaf-02` (`192.0.2.11`) whose gNMI endpoint is unreachable
- **WHEN** a capture executes for `sr:leaf-02`
- **THEN** the execution records a gNMI failure for `sr:leaf-02` and MUST NOT fall back to SSH

#### Scenario: Historical provenance remains unknown and per-capture transport is preserved on revision reuse
- **GIVEN** a historical pre-migration revision and capture with `transport_used: NULL`, and a newer revision first captured over `ssh` whose identical config is later re-captured over `telnet`
- **WHEN** operators query captures and revisions
- **THEN** the historical rows report `transport_used: NULL` (matching only `transport_used:unknown`, never `transport_used:ssh`), the revision keeps its initial `transport_used: "ssh"`, and the two capture rows report `transport_used: "ssh"` and `transport_used: "telnet"` respectively

### Requirement: Unified Parameterized Scripts, Diagnostics, and Dual Mixed-Fleet Mode
The system SHALL extend `platform.ncm_scripts` with `execution_kind` (`cli_chasm`, `gnmi_set`, `dual`) and `gnmi_operations` (`jsonb` array of `{op, origin, path, encoding: "json_ietf", value_template}` where `op` is `update`, `replace`, or `delete`), sharing the typed `variables` schema (`name`, `type`, `default`, `required`, `secret`) and `AshCloak` secret encryption.
The system SHALL extend `platform.ncm_diagnostics` with `execution_kind` (`cli_chasm`, `gnmi_get`, `dual`), `gnmi_origin`, `gnmi_paths`, `gnmi_data_type` (`CONFIG`, `STATE`, `OPERATIONAL`, `ALL`), `gnmi_encoding` (`json_ietf`), and the same typed `variables` schema and `AshCloak` encrypted runtime secret handling as `platform.ncm_scripts`.
In `dual` mode, a single `NcmExecution` SHALL resolve transport and compiled payload per target device so legacy CLI devices and modern gNMI/YANG devices run together inside one durable rollout.

#### Scenario: Dual script targets mixed legacy CLI and modern gNMI fleet
- **GIVEN** a `dual` `NcmScript` defining both a Cisco IOS `cli_template` and `gnmi_operations` for `openconfig-interfaces` description updates
- **WHEN** an authorized operator executes the script against `sr:edge-01` (Cisco IOS, SSH) and `sr:leaf-01` (Arista EOS, gNMI with `gnmi_config` credential and `gnmi_write_enabled: true`)
- **THEN** one `NcmExecution` creates two `NcmExecutionTarget` rows, dispatching a Chasm `C_SEQUENCE` command with `transport_used: "ssh"` to `sr:edge-01` and an atomic gNMI `SetRequest` with `transport_used: "gnmi"` to `sr:leaf-01`

#### Scenario: Dual diagnostic compiles typed variables and captures CLI show output and gNMI operational state
- **GIVEN** a `dual` `NcmDiagnostic` declaring a typed variable `vrf_name` (`type: "string"`) with `show bgp vrf $vrf_name summary` for legacy CLI and `gnmi_paths: ["/network-instances/network-instance[name=$vrf_name]/protocols/protocol/bgp"]` with `gnmi_data_type: "STATE"` and `gnmi_encoding: "json_ietf"`
- **WHEN** executed against a mixed fleet with `vrf_name: "prod-core"`
- **THEN** Core compiles the escaped gNMI Get path, collects CLI text from SSH targets and `JSON_IETF` operational state from gNMI targets under the same execution record, and encrypts any `secret: true` runtime diagnostic variables via `AshCloak`

### Requirement: JSON-Type-Safe Variable Interpolation and Path Key Escaping
The system SHALL perform typed, node-level JSON interpolation for `gnmi_set` `value_template` payloads and strict gNMI/RFC 7951 path key escaping for `[key=$var]` segments in both scripts and diagnostics rather than raw string concatenation.
YANG element names and `origin` MUST remain static literals in the authored script or diagnostic template; variable placeholders outside `[key=$var]` key values, invalid types, malformed JSON structures, newlines/NUL bytes in path keys, and unescaped bracket injections MUST be rejected before dispatch or preview.

#### Scenario: Typed interpolation preserves integer and boolean JSON types and blocks injection
- **GIVEN** a `gnmi_set` script with variables `mtu` (`type: "integer"`), `enabled` (`type: "boolean"`), and `desc` (`type: "string"`)
- **WHEN** compiled with `mtu: 9216`, `enabled: true`, and `desc: "uplink\"}, \"delete\": [\"/\"]"`
- **THEN** `mtu` renders as JSON integer `9216`, `enabled` renders as JSON boolean `true`, and `desc` renders as a safely escaped JSON string literal without introducing extra JSON keys or operations

#### Scenario: Path key escaping rejects bracket injection and element-name placeholders
- **GIVEN** a `gnmi_set` or `gnmi_get` template targeting `/interfaces/interface[name=$iface]/config/description` and a malformed template targeting `/interfaces/$node_name/config`
- **WHEN** compiled with `iface: "Ethernet1]/../system"` and `node_name: "system"`
- **THEN** the compiler strictly escapes or rejects the key injection so the parsed gNMI `Path` remains inside the single `interface` element key, and unconditionally rejects the `$node_name` element-name placeholder

### Requirement: Atomic gNMI Execution, Pre-Dispatch Rollback Guard, Ambiguous-Dispatch Reconciliation, and Dry-Run Preview
The system SHALL extend the prerequisite `NcmExecution` and `NcmExecutionTarget` durable checkpoints (`:pending -> :pre_backup -> :executing -> :post_backup -> :verifying -> :completed`, `:rolling_back -> :rolled_back | :rollback_failed`, `:indeterminate`, `:failed`) with durable pre-dispatch fencing (`dispatched_return_id`, `dispatched_phase`, `dispatched_at`, `reconciliation_snapshot_revision_id`) for gNMI targets.
For gNMI `script` targets, `:pre_backup` SHALL issue gNMI `Get(CONFIG)` (`JSON_IETF`) for target roots or `rollback_paths` stored under `config_kind: :scoped_gnmi`.
Before dispatching the forward `:executing` `SetRequest`, Core SHALL verify that the complete serialized forward command (including dispatch envelope overhead) is `<= 64 KiB` AND, when `rollback_on_failure` is `true`, SHALL construct the complete inverse rollback `SetRequest` from `:pre_backup` and verify that the complete serialized rollback command (including dispatch envelope overhead) is `<= 64 KiB`; if the inverse command exceeds `64 KiB`, Core MUST reject the mutation with `rollback_payload_too_large` and MUST NOT issue the forward `SetRequest`.
Once `dispatched_at` is persisted for `:executing` or `:rolling_back`, Core and the add-on MUST NOT re-issue the mutating `SetRequest` (or increment an attempt to mint a new `return_id`) after a restart or timeout; Core SHALL reconcile via read-only `Get(CONFIG)` after a bounded relay grace window and transition to `:indeterminate` (or `:rollback_failed` with `dispatch_outcome_indeterminate` for rollbacks) if no terminal receipt arrives.
The system SHALL provide API-first dry-run previews for both scripts (`POST /api/v1/ncm/scripts/:id/preview`) and diagnostics (`POST /api/v1/ncm/diagnostics/:id/preview`) rendering compiled paths and `JSON_IETF` values with every `secret: true` variable redacted.

#### Scenario: Oversized rollback payload is rejected before issuing forward Set
- **GIVEN** a `gnmi_set` script with `rollback_on_failure: true` issuing a small `delete` operation on an ACL subtree whose `:pre_backup` `JSON_IETF` state produces an 80 KiB restoring `replace` command
- **WHEN** `:pre_backup` completes and Core prepares to enter `:executing`
- **THEN** Core verifies the serialized inverse rollback command including dispatch envelope overhead, sees it exceeds `64 KiB`, transitions the target to `:failed` with `rollback_payload_too_large`, and dispatches zero forward `SetRequest` RPCs

#### Scenario: Atomic gNMI Set executes and rolls back cleanly on verification failure
- **GIVEN** a `gnmi_set` script with `rollback_on_failure: true` modifying `/interfaces/interface[name=Ethernet1]/config` on `sr:leaf-01` whose forward and inverse rollback commands each fit within `64 KiB`
- **WHEN** `:pre_backup` captures the prior `JSON_IETF` subtree, `:executing` applies the atomic `SetRequest`, and post-change compliance verification fails
- **THEN** `NcmExecutionTarget` persists the rollback dispatch fence, transitions to `:rolling_back`, sends one atomic gNMI `SetRequest` restoring the pre-backup subtree, and marks `:rolled_back` upon confirmed relay receipt

#### Scenario: Core or add-on restart after mutating Set dispatch reconciles without re-issuing mutation
- **GIVEN** a gNMI target with `dispatched_phase: "executing"` (or `"rolling_back"`) and `dispatched_at` durably persisted before Core or `serviceradar-ncm-chasm` restarts prior to relay result persistence
- **WHEN** Core recovers the in-flight target and no terminal relay receipt arrives within the grace window
- **THEN** Core MUST NOT re-send the `SetRequest` (with the same or a new `return_id`), issues a read-only `Get(CONFIG)` snapshot stored in `reconciliation_snapshot_revision_id`, and transitions the target to `:indeterminate` (or `:rollback_failed` with `dispatch_outcome_indeterminate` for rollback)

#### Scenario: Dry-run previews for scripts and diagnostics redact secret variables and perform no mutation
- **GIVEN** a `gnmi_set` script declaring a `secret: true` variable `bgp_md5_key` and a `gnmi_get` diagnostic declaring a typed variable `iface` and `secret: true` variable `audit_token`
- **WHEN** an operator calls `POST /api/v1/ncm/scripts/:id/preview` or `POST /api/v1/ncm/diagnostics/:id/preview` with runtime values
- **THEN** each response returns the compiled `origin`, escaped `path` / `gnmi_paths`, and (for scripts) `op` and `JSON_IETF` payload with secret variables replaced by `"[REDACTED]"`, creates no `NcmExecution`, and dispatches no RPC

### Requirement: Pure-Go gNMI Driver in serviceradar-ncm-chasm
The pure-Go native add-on `serviceradar-ncm-chasm` SHALL implement a native Go gNMI client (`github.com/openconfig/gnmi/proto/gnmi`, zero Python) supporting `Capabilities`, `Get` (`JSON_IETF`), and atomic `Set` (`JSON_IETF`) over gRPC with verified TLS or mTLS (`mtls` / `tls` only; plaintext and skip-verify modes MUST be rejected) and credential metadata sourced exclusively from unified CNPG `gnmi_config` credentials.
The add-on SHALL preserve multi-notification `origin`, `prefix`, `update.path`, and verbatim `json_ietf_val` bytes in `serviceradar.gnmi_config_snapshot.v1` payloads, keep all credentials and client private keys in memory only, redact secrets from traces and errors, never auto-retry mutating `Set` RPCs on disconnect/timeout, accept commands `<= 64 KiB` via `record-return:v1`, and stream verbatim payloads back in `<= 256 KiB` chunks via `record-relay:v1`.

#### Scenario: In-process fake gNMI gRPC server verifies Capabilities, multi-notification Get, and atomic Set
- **GIVEN** an in-process fake gNMI gRPC server configured with verified TLS/mTLS and credential metadata checks on an ephemeral loopback port returning multi-notification `GetResponse` messages with distinct prefixes and update paths
- **WHEN** `serviceradar-ncm-chasm` executes `Capabilities`, `Get(CONFIG)`, and an atomic `Set` via `record-return:v1`
- **THEN** the add-on returns chunked `record-relay:v1` frames (`<= 256 KiB`) carrying `transport_used: "gnmi"`, `config_format: "yang_json_ietf"`, `yang_models`, `scope_paths`, and a verbatim `serviceradar.gnmi_config_snapshot.v1` payload preserving every notification's `origin`, `prefix`, `update.path`, and `val_json_ietf` bytes with passwords and private keys redacted from `trace_redacted`

### Requirement: Rust Downparser v3 Canonicalization, Scoped Path Identity, YANG Decomposition, Semantic Diff, and Compliance
`rust/network-config-downparser` (`network_config_v3`) and `elixir/serviceradar_core/native/network_config_nif` SHALL deterministically canonicalize `yang_json_ietf` snapshots by combining each update's resolved `(origin, prefix + update.path)` with recursively key-sorted `JSON_IETF` values for SHA-256 `content_hash` while keeping stored `body` verbatim.
The downparser SHALL decompose YANG subtrees into `network_config_stanzas` with canonical `yang_path` (anchored at each update's resolved `origin`, `prefix`, and `update.path`), `config_format: "yang_json_ietf"`, and extracted facts for `openconfig-interfaces`, `openconfig-network-instance`, `openconfig-acl`, and `openconfig-system`, continuing to populate `platform.network_config_interface_facts`.
The downparser SHALL compute semantic JSON/YANG leaf-path diffs (`added`, `removed`, `changed`) alongside line-anchored unified diffs and evaluate YANG-path/JSON-value compliance assertions alongside CLI rules.

#### Scenario: Key-order jitter yields identical content hash while distinct scoped paths never collide
- **GIVEN** two `yang_json_ietf` snapshots for `sr:leaf-01` on `/interfaces/interface[name=Ethernet1]/config` containing identical keys and values serialized in different object key orders, and a third scoped snapshot for `/interfaces/interface[name=Ethernet2]/config/description` returning the exact same JSON string value as `/interfaces/interface[name=Ethernet1]/config/description`
- **WHEN** `network_config_v3` computes `content_hash`, canonical `yang_path` stanzas, and semantic diffs
- **THEN** the two key-order-jittered `Ethernet1` snapshots produce the identical SHA-256 `content_hash` and zero semantic leaf changes while retaining verbatim `body` bytes
- **AND** the `Ethernet1` and `Ethernet2` scoped snapshots produce distinct SHA-256 `content_hash` values and distinct `yang_path` stanzas without colliding

#### Scenario: YANG compliance rule evaluates OpenConfig leaf values
- **GIVEN** a compliance pack rule using `match_kind: "yang_path_equals"` on `/system/config/hostname` or `yang_path_exists` on `/system/ntp/servers/server`
- **WHEN** evaluated against a `yang_json_ietf` revision from `sr:leaf-01`
- **THEN** the compliance engine records `compliant` or `non_compliant` citing the canonical `yang_path` and actual value

### Requirement: API-First, NarrowScopes, SRQL, and Web-NG UI Parity
The system SHALL expose authenticated, RBAC-protected HTTP/JSON APIs under `/api/v1/ncm/...` including `POST /api/v1/ncm/capabilities` (rejecting raw credentials with HTTP 400), `POST /api/v1/ncm/scripts/:id/preview`, `POST /api/v1/ncm/diagnostics/:id/preview`, and `config_format` (`cli_text | yang_json_ietf`), `transport_used` (`ssh | telnet | gnmi | unknown`), and `yang_path` filters, registering new routes in `ServiceRadarWebNGWeb.Auth.NarrowScopes` (`ncm.read`, `ncm.operate`).
SRQL entities `in:network_config_revisions` (alias `in:config_revisions`) and `in:network_config_stanzas` (alias `in:config_stanzas`) SHALL project and filter `config_format`, `transport_used` (including `unknown` for `NULL` provenance), `yang_models`, `scope_paths`, and `yang_path` behind `ncm.configs.view` RBAC.
Web-NG LiveView UI (pure Tailwind v4 + `sr-*` tokens, zero daisyUI) SHALL render transport/format badges (`gNMI / YANG`, `SSH / Chasm`, `Telnet / Chasm`, and `Unknown / Legacy` when `transport_used` is `NULL`), a collapsible JSON/YANG tree viewer with semantic path diff toggle alongside raw verbatim CLI diff, a unified Script/Diagnostic authoring mode switch (`CLI Template` / `gNMI YANG` / `Dual Mixed-Fleet`) with API-backed live redacted preview, and a Device gNMI Capabilities / YANG Models inspector panel displaying `CapabilityResponse` fields separately from control-plane `Config Eligibility`.

#### Scenario: Capabilities endpoint rejects raw credentials and NarrowScopes enforces access across previews and probes
- **GIVEN** a caller posting `POST /api/v1/ncm/capabilities` containing a raw `password` or `client_key` field
- **WHEN** the API controller handles the request
- **THEN** it returns HTTP 400 `raw_credentials_not_allowed` without dialing the target
- **AND** a token scoped only to `ncm.read` is denied `POST /api/v1/ncm/capabilities` while allowed both `POST /api/v1/ncm/scripts/:id/preview` and `POST /api/v1/ncm/diagnostics/:id/preview`

#### Scenario: SRQL queries filter mixed CLI, gNMI/YANG, and unknown-provenance revisions and stanzas
- **GIVEN** an authorized caller holding `ncm.configs.view`
- **WHEN** executing `in:config_revisions transport_used:gnmi config_format:yang_json_ietf`, `in:config_revisions transport_used:unknown`, or `in:config_stanzas yang_path:"/interfaces/interface%"`
- **THEN** SRQL returns matching rows projecting `config_format`, `transport_used`, `yang_models`, `scope_paths` (for revisions), and `yang_path` (for stanzas), never returning `NULL`-provenance rows for `transport_used:ssh`
