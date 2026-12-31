## ADDED Requirements

### Requirement: Unified Multi-Transport Profile and Verbatim Revision Schema
The system SHALL extend `platform.network_config_profiles.transport` to accept `ssh`, `telnet`, `gnmi`, and `auto`, storing gNMI settings (`gnmi_encoding`, `gnmi_origin`, `gnmi_paths`, `gnmi_tls_mode`, `gnmi_port`, `gnmi_server_name`) on the profile and using only unified CNPG credentials from `platform.network_credential_secrets` and `platform.network_credential_rules`.
The system SHALL extend `platform.network_config_revisions` with `config_format` (`cli_text`, `yang_json_ietf`, `yang_json`, `yang_xml`), `transport_used` (`ssh`, `telnet`, `gnmi`), and `yang_models` (`jsonb` array of `{name, organization, version}`), keeping `body` verbatim and gated by `ncm.configs.view` RBAC.
The system SHALL extend `platform.network_config_stanzas` with nullable `yang_path` and `config_format` so CLI stanzas and YANG subtrees share one storage, BM25/trigram/SRQL search, and compliance surface.

#### Scenario: Auto transport selects gNMI when capabilities confirm writable config support
- **GIVEN** an NCM profile with `transport: "auto"` targeting device `sr:leaf-01` (`192.0.2.10`) whose DPI metadata includes `gnmi.candidate`, whose verified gNMI `Capabilities` advertise `JSON_IETF` and writable OpenConfig modules, and which matches a CNPG `gnmi` credential rule
- **WHEN** a backup or execution resolves transport for `sr:leaf-01`
- **THEN** Core selects `transport_used: "gnmi"` and captures a verbatim revision with `config_format: "yang_json_ietf"` and populated `yang_models`

#### Scenario: Auto transport falls back to Chasm SSH for legacy device
- **GIVEN** an NCM profile with `transport: "auto"` targeting legacy device `sr:edge-01` (`192.0.2.20`) with no verified gNMI `Capabilities` and a matching CNPG SSH credential rule
- **WHEN** a backup resolves transport for `sr:edge-01`
- **THEN** Core selects `transport_used: "ssh"` and captures a verbatim revision with `config_format: "cli_text"` via Chasm SSH

#### Scenario: Explicit gNMI transport fails fast without silently downgrading to SSH
- **GIVEN** an NCM profile with `transport: "gnmi"` targeting `sr:leaf-02` (`192.0.2.11`) whose gNMI endpoint is unreachable
- **WHEN** a capture executes for `sr:leaf-02`
- **THEN** the execution records a gNMI failure for `sr:leaf-02` and MUST NOT fall back to SSH

### Requirement: Unified Parameterized Scripts, Diagnostics, and Dual Mixed-Fleet Mode
The system SHALL extend `platform.ncm_scripts` with `execution_kind` (`cli_chasm`, `gnmi_set`, `dual`) and `gnmi_operations` (`jsonb` array of `{op, origin, path, encoding, value_template}` where `op` is `update`, `replace`, or `delete`), sharing the typed `variables` schema (`name`, `type`, `default`, `required`, `secret`) and `AshCloak` secret encryption.
The system SHALL extend `platform.ncm_diagnostics` with `execution_kind` (`cli_chasm`, `gnmi_get`, `dual`), `gnmi_paths`, `gnmi_data_type` (`CONFIG`, `STATE`, `OPERATIONAL`, `ALL`), and `gnmi_encoding`.
In `dual` mode, a single `NcmExecution` SHALL resolve transport and compiled payload per target device so legacy CLI devices and modern gNMI/YANG devices run together inside one durable rollout.

#### Scenario: Dual script targets mixed legacy CLI and modern gNMI fleet
- **GIVEN** a `dual` `NcmScript` defining both a Cisco IOS `cli_template` and `gnmi_operations` for `openconfig-interfaces` description updates
- **WHEN** an authorized operator executes the script against `sr:edge-01` (Cisco IOS, SSH) and `sr:leaf-01` (Arista EOS, gNMI)
- **THEN** one `NcmExecution` creates two `NcmExecutionTarget` rows, dispatching a Chasm `C_SEQUENCE` command with `transport_used: "ssh"` to `sr:edge-01` and an atomic gNMI `SetRequest` with `transport_used: "gnmi"` to `sr:leaf-01`

#### Scenario: Dual diagnostic captures CLI show output and gNMI operational state
- **GIVEN** a `dual` `NcmDiagnostic` with `show bgp summary` for legacy CLI and `gnmi_paths: ["/network-instances/network-instance/protocols/protocol/bgp"]` with `gnmi_data_type: "STATE"`
- **WHEN** executed against a mixed fleet
- **THEN** Core collects CLI text from SSH targets and `JSON_IETF` operational state from gNMI targets under the same execution record

### Requirement: JSON-Type-Safe Variable Interpolation and Path Key Escaping
The system SHALL perform typed, node-level JSON interpolation for gNMI `value_template` payloads and strict gNMI/RFC 7951 path key escaping for `[key=$var]` segments rather than raw string concatenation.
Invalid types, malformed JSON structures, newlines/NUL bytes in path keys, and unescaped bracket injections MUST be rejected before dispatch or preview.

#### Scenario: Typed interpolation preserves integer and boolean JSON types and blocks injection
- **GIVEN** a `gnmi_set` script with variables `mtu` (`type: "integer"`), `enabled` (`type: "boolean"`), and `desc` (`type: "string"`)
- **WHEN** compiled with `mtu: 9216`, `enabled: true`, and `desc: "uplink\"}, \"delete\": [\"/\"]"`
- **THEN** `mtu` renders as JSON integer `9216`, `enabled` renders as JSON boolean `true`, and `desc` renders as a safely escaped JSON string literal without introducing extra JSON keys or operations

#### Scenario: Path key escaping rejects bracket injection
- **GIVEN** a `gnmi_set` operation targeting `/interfaces/interface[name=$iface]/config/description`
- **WHEN** compiled with `iface: "Ethernet1]/../system"`
- **THEN** the compiler rejects or strictly escapes the key so the parsed gNMI `Path` contains a single `interface` element key and cannot escape the target subtree

### Requirement: Atomic gNMI Execution, Dry-Run Preview, and Subtree Rollback
The system SHALL reuse `NcmExecution` and `NcmExecutionTarget` durable checkpoints (`:pending -> :pre_backup -> :executing -> :post_backup -> :verifying -> :completed`, `:rolling_back -> :rolled_back | :rollback_failed`, `:failed`) with deterministic `return_id` correlation for gNMI targets.
For gNMI `script` targets, `:pre_backup` SHALL issue gNMI `Get(CONFIG)` for target roots or `rollback_paths`, `:executing` SHALL issue one atomic gNMI `SetRequest` (enforcing the `<= 64 KiB` `record-return:v1` command limit before dispatch), `:post_backup` SHALL issue gNMI `Get(CONFIG)`, and `:rolling_back` SHALL issue one atomic gNMI `SetRequest` (`replace`/`delete`) restoring the captured pre-backup `JSON_IETF` subtree(s).
The system SHALL provide a dry-run preview rendering interpolated paths and `JSON_IETF` values with every `secret: true` variable redacted.

#### Scenario: Atomic gNMI Set executes and rolls back cleanly on verification failure
- **GIVEN** a `gnmi_set` script with `rollback_on_failure: true` modifying `/interfaces/interface[name=Ethernet1]/config` on `sr:leaf-01`
- **WHEN** `:pre_backup` captures the prior `JSON_IETF` subtree, `:executing` applies the atomic `SetRequest`, and post-change compliance verification fails
- **THEN** `NcmExecutionTarget` transitions to `:rolling_back`, sends one atomic gNMI `SetRequest` restoring the pre-backup subtree, and marks `:rolled_back` without re-sending the failed mutation after a Core restart

#### Scenario: Dry-run preview redacts secret variables and performs no mutation
- **GIVEN** a `gnmi_set` script declaring a `secret: true` variable `bgp_md5_key`
- **WHEN** an operator calls `POST /api/v1/ncm/scripts/:id/preview` with runtime values including `bgp_md5_key: "synthetic-secret-value"`
- **THEN** the response returns the interpolated `origin`, `path`, `op`, and `JSON_IETF` payload with `bgp_md5_key` replaced by `"[REDACTED]"`, creates no `NcmExecution`, and dispatches no RPC

### Requirement: Pure-Go gNMI Driver in serviceradar-ncm-chasm
The pure-Go native add-on `serviceradar-ncm-chasm` (`go/cmd/serviceradar-ncm-chasm/`) SHALL implement a native Go gNMI client (`github.com/openconfig/gnmi/proto/gnmi`, zero Python) supporting `Capabilities`, `Get`, and atomic `Set` over gRPC with TLS/mTLS and credential metadata sourced exclusively from unified CNPG credentials.
The add-on SHALL keep all credentials and client private keys in memory only, redact secrets from traces and errors, accept commands `<= 64 KiB` via `record-return:v1`, and stream verbatim payloads back in `<= 256 KiB` chunks via `record-relay:v1`.

#### Scenario: In-process fake gNMI gRPC server verifies Capabilities, Get, and atomic Set
- **GIVEN** an in-process fake gNMI gRPC server configured with TLS/mTLS and credential metadata checks on an ephemeral loopback port
- **WHEN** `serviceradar-ncm-chasm` executes `Capabilities`, `Get(CONFIG)`, and an atomic `Set` via `record-return:v1`
- **THEN** the add-on returns chunked `record-relay:v1` frames (`<= 256 KiB`) carrying `transport_used: "gnmi"`, `config_format: "yang_json_ietf"`, `yang_models`, and verbatim payload bytes with passwords and private keys redacted from `trace_redacted`

### Requirement: Rust Downparser v3 Canonicalization, YANG Decomposition, Semantic Diff, and Compliance
`rust/network-config-downparser` (`network_config_v3`) and `elixir/serviceradar_core/native/network_config_nif` SHALL deterministically canonicalize `JSON_IETF`/`JSON` configs (sorted object keys) for SHA-256 `content_hash` while keeping stored `body` verbatim.
The downparser SHALL decompose YANG subtrees into `network_config_stanzas` with canonical `yang_path`, `config_format`, and extracted facts for `openconfig-interfaces`, `openconfig-network-instance`, `openconfig-acl`, and `openconfig-system`, continuing to populate `platform.network_config_interface_facts`.
The downparser SHALL compute semantic JSON/YANG leaf-path diffs (`added`, `removed`, `changed`) alongside line-anchored unified diffs and evaluate YANG-path/JSON-value compliance assertions alongside CLI rules.

#### Scenario: Key-order jitter yields identical content hash and zero diff
- **GIVEN** two `yang_json_ietf` payloads for `sr:leaf-01` containing identical keys and values serialized in different object key orders
- **WHEN** `network_config_v3` computes `content_hash` and semantic diff
- **THEN** both payloads produce the identical SHA-256 `content_hash` and zero semantic leaf changes while retaining verbatim bytes in `body`

#### Scenario: YANG compliance rule evaluates OpenConfig leaf values
- **GIVEN** a compliance pack rule using `match_kind: "yang_path_equals"` on `/system/config/hostname` or `yang_path_exists` on `/system/ntp/servers/server`
- **WHEN** evaluated against a `yang_json_ietf` revision from `sr:leaf-01`
- **THEN** the compliance engine records `compliant` or `non_compliant` citing the canonical `yang_path` and actual value

### Requirement: API-First, NarrowScopes, SRQL, and Web-NG UI Parity
The system SHALL expose authenticated, RBAC-protected HTTP/JSON APIs under `/api/v1/ncm/...` including `POST /api/v1/ncm/capabilities` (rejecting raw credentials with HTTP 400), `POST /api/v1/ncm/scripts/:id/preview`, and `config_format`, `transport_used`, and `yang_path` filters, registering new routes in `ServiceRadarWebNGWeb.Auth.NarrowScopes` (`ncm.read`, `ncm.operate`).
SRQL entities `in:network_config_revisions` (alias `in:config_revisions`) and `in:network_config_stanzas` (alias `in:config_stanzas`) SHALL project and filter `config_format`, `transport_used`, `yang_models`, and `yang_path` behind `ncm.configs.view` RBAC.
Web-NG LiveView UI (pure Tailwind v4 + `sr-*` tokens, zero daisyUI) SHALL render transport/format badges (`gNMI / YANG`, `SSH / Chasm`, `Telnet / Chasm`), a collapsible JSON/YANG tree viewer with semantic path diff toggle alongside raw verbatim CLI diff, a unified Script/Diagnostic authoring mode switch (`CLI Template` / `gNMI YANG` / `Dual Mixed-Fleet`) with live redacted preview, and a Device gNMI Capabilities / YANG Models inspector panel.

#### Scenario: Capabilities endpoint rejects raw credentials and NarrowScopes enforces access
- **GIVEN** a caller posting `POST /api/v1/ncm/capabilities` containing a raw `password` or `client_key` field
- **WHEN** the API controller handles the request
- **THEN** it returns HTTP 400 `raw_credentials_not_allowed` without dialing the target
- **AND** a token scoped only to `ncm.read` is denied `POST /api/v1/ncm/capabilities` while allowed `POST /api/v1/ncm/scripts/:id/preview`

#### Scenario: SRQL queries filter mixed CLI and gNMI/YANG revisions and stanzas
- **GIVEN** authorized caller holding `ncm.configs.view`
- **WHEN** executing `in:config_revisions transport_used:gnmi config_format:yang_json_ietf` or `in:config_stanzas yang_path:"/interfaces/interface%"`
- **THEN** SRQL returns matching rows projecting `config_format`, `transport_used`, `yang_models` (for revisions), and `yang_path` (for stanzas)
