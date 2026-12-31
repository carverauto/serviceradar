# Change: Add gNMI / OpenConfig / YANG Network Configuration Management

## Why

ServiceRadar's Network Configuration Management roadmap builds on two pending
prerequisite layers: Proposal 2 (`add-chasm-network-config-management`), which
introduces the pure-Go Chasm-backed SSH capture add-on (`serviceradar-ncm-chasm`),
profiles, chronological captures, hierarchical stanzas, BM25/trigram search,
compliance packs, API, SRQL, and LiveView Config Backups UI; and the pending
NCM Durable Execution prerequisite, which introduces Chasm Telnet support,
parameterized CLI scripts and diagnostics (`platform.ncm_scripts`,
`platform.ncm_diagnostics`), and `AshStateMachine` + `AshOban` durable rollouts
(`platform.ncm_executions`, `platform.ncm_execution_targets`). Modern network
operating systems (Arista EOS, Nokia SR Linux, Cisco IOS-XR, SONiC, Cumulus)
expose model-driven configuration over gNMI (`Capabilities`, `Get`, atomic
`Set`) using OpenConfig/YANG and `JSON_IETF`, which eliminates fragile
screen-scraping, provides typed atomic updates and subtree rollbacks, and
enables clean semantic diffs. Extending NCM to support both legacy CLI (Chasm
SSH/Telnet) and modern gNMI/YANG behind one unified schema, durable rollout
engine, credential model, downparser, API, SRQL surface, and UI lets operators
manage mixed-vendor fleets in a single workflow with zero Python.

## Prerequisites

This proposal is strictly additive on top of the following prerequisite stack
and cannot be implemented until both pending prerequisites are merged:

1. **Implemented on `staging`**: `platform.network_config_revisions`,
   `platform.network_config_interface_facts`, `rust/network-config-downparser`
   (`network_config_v1`), `ServiceRadar.Credentials.NativeDescriptors.gnmi/0`,
   `POST /api/v1/gnmi/capabilities/probe` (`GnmiCapabilitiesController`),
   `GnmiTargetAssignment.capabilities_cache`, and passive DPI `gnmi.candidate`
   detection.
2. **Pending Prerequisite 1 (`add-chasm-network-config-management`, Proposal 2)**:
   introduces the `serviceradar-ncm-chasm` Go native add-on,
   `platform.network_config_profiles`, `platform.network_config_captures`,
   `platform.network_config_stanzas`, `network_config_v2` downparser,
   compliance policy packs, BM25/trigram search, NCM HTTP API, SRQL entities,
   and Config Backups LiveView UI (read-only SSH capture).
3. **Pending Prerequisite 2 (NCM Durable Execution Foundation -- prerequisite
   proposal/branch required before implementation)**: introduces Chasm Telnet
   support, `platform.ncm_scripts`, `platform.ncm_diagnostics`,
   `platform.ncm_executions` (`AshStateMachine`, `AshPaperTrail.Resource`,
   `AshCloak`), `platform.ncm_execution_targets` (`AshStateMachine`,
   `AshOban`), `ChasmCompiler`, `Orchestrator`, `RelayConsumer`, and
   `NarrowScopes` (`ncm.read`, `ncm.operate`, `ncm.restore`).

## What Changes

- **Unified multi-transport, credential-purpose, and config-format schema**:
  - Extend `platform.network_config_profiles.transport` to
    `'ssh' | 'telnet' | 'gnmi' | 'auto'`. Because gNMI `CapabilityResponse`
    (`gnmi.proto`) reports only `supported_models`, `supported_encodings`, and
    `gNMI_version` with no writability indicator, `'auto'` mode combines
    verified `CapabilityResponse` evidence (`JSON_IETF` encoding and matching
    OpenConfig/YANG models, integrating with DPI `gnmi.candidate` and the
    capabilities cache), a dedicated `gnmi_config` CNPG credential rule, and
    independent control-plane configuration eligibility (`config_read_verified`
    for reads; explicit `gnmi_write_enabled` for writes). When eligibility is
    unknown, `'auto'` falls back safely to Chasm `'ssh'`.
  - Add `gnmi_config` as a dedicated purpose in
    `ServiceRadar.Credentials.NativeDescriptors.gnmi/0` alongside
    `gnmi_subscribe` so telemetry-only subscription rules never silently
    authorize configuration `Get`/`Set` operations.
  - Add gNMI profile columns: `gnmi_encoding` (`json_ietf` only),
    `gnmi_origin` (`openconfig | "" | vendor`), `gnmi_paths` (config roots,
    default `["/"]`), `gnmi_tls_mode` (`mtls | tls` only; verified TLS/mTLS
    required), `gnmi_port` (nullable override, defaulting to `6030` or `9339`
    by vendor/capability record), `gnmi_server_name` (optional TLS SNI
    override), and `gnmi_write_enabled` (boolean default `false`), using ONLY
    unified CNPG credentials (`platform.network_credential_secrets` /
    `platform.network_credential_rules`).
  - Extend `platform.network_config_revisions` with `config_format`
    (`cli_text | yang_json_ietf`), nullable `transport_used`
    (`ssh | telnet | gnmi | NULL`, preserving `NULL` for historical rows with
    unknown provenance and recording initial-capture transport on new rows),
    `yang_models` (`jsonb` array of `{name, organization, version}` from gNMI
    `Capabilities`), `scope_paths` (`jsonb` array of `{origin, path}`), and
    extended `config_kind` (`running | startup | scoped_gnmi`). Stored `body`
    remains 100% verbatim (no scrubbing, `sensitive? true`, strict
    `ncm.configs.view` RBAC) using a structured verbatim snapshot envelope for
    gNMI captures that preserves every notification's `origin`, `prefix`,
    `update.path`, and raw `json_ietf_val` bytes.
  - Extend `platform.network_config_captures` with nullable `transport_used`
    (`ssh | telnet | gnmi | NULL`) and `config_format`
    (`cli_text | yang_json_ietf`) so each chronological capture records its
    own transport provenance even when an identical config reuses a
    content-addressed revision.
  - Extend `platform.network_config_stanzas` with nullable `yang_path`
    (canonical OpenConfig/YANG path such as
    `/interfaces/interface[name=Ethernet1]`) and `config_format`
    (`cli_text | yang_json_ietf`), unifying CLI stanzas and YANG subtrees
    under one table, one BM25 (`text_config = 'simple'`) / `tsvector` /
    `pg_trgm` / SRQL search surface, and one compliance engine.
- **Unified Scripts, Diagnostics, and Dual Mixed-Fleet Mode**:
  - Extend `platform.ncm_scripts` with `execution_kind`
    (`cli_chasm | gnmi_set | dual`) and `gnmi_operations` (`jsonb` array of
    `{op: "update" | "replace" | "delete", origin, path, encoding: "json_ietf", value_template}`),
    sharing the typed `variables` schema (`name`, `type`, `default`,
    `required`, `secret`) and `AshCloak` secret encryption.
  - Extend `platform.ncm_diagnostics` with `execution_kind`
    (`cli_chasm | gnmi_get | dual`), `gnmi_origin`, `gnmi_paths`,
    `gnmi_data_type` (`CONFIG | STATE | OPERATIONAL | ALL`), `gnmi_encoding`
    (`json_ietf`), and the exact same typed `variables` schema and `AshCloak`
    encrypted runtime secret handling as `platform.ncm_scripts`.
  - Enforce JSON-type-safe variable interpolation for `gnmi_set` payloads
    (strict typed coercion for `integer`, `boolean`, `ipv4`, `cidr`, `string`,
    and `secret`) and gNMI/RFC 7951 path key escaping for `[key=$var]` in both
    scripts and diagnostics, keeping YANG element names and `origin` static
    literals in the authored template.
  - Support `dual` mode so a single Script or Diagnostic executes across a
    mixed-vendor fleet (e.g., legacy Cisco IOS via Chasm SSH alongside Arista
    EOS / Nokia SR Linux / IOS-XR / SONiC via gNMI/YANG) inside one durable
    `NcmExecution`, resolving transport and payload per `NcmExecutionTarget`.
- **Atomic gNMI Execution, Pre-Dispatch Rollback Guard, Ambiguous-Dispatch Reconciliation, and Dry-Run Preview**:
  - Extend the `NcmExecution` and `NcmExecutionTarget` durable workflow
    (`:pending -> :pre_backup -> :executing -> :post_backup -> :verifying -> :completed`,
    `:rolling_back -> :rolled_back | :rollback_failed`, `:indeterminate`,
    `:failed`) with durable pre-dispatch fencing (`dispatched_return_id`,
    `dispatched_phase`, `dispatched_at`, `reconciliation_snapshot_revision_id`)
    so restarts or timeouts after a `SetRequest` is sent never blindly
    re-issue a forward or rollback `SetRequest`, reconciling instead via
    read-only `Get(CONFIG)` and transitioning to `:indeterminate` (or
    `:rollback_failed`) if no terminal relay receipt arrives.
  - For gNMI targets: `:pre_backup` performs gNMI `Get(CONFIG)` for target
    root/subtrees (`config_kind: :scoped_gnmi`); when `rollback_on_failure`
    is enabled, Core builds the complete inverse rollback `SetRequest` and
    verifies that BOTH the forward command and the serialized inverse rollback
    command (including full dispatch envelope overhead) fit within the
    `64 KiB` `record-return:v1` limit BEFORE issuing the forward `SetRequest`;
    `:executing` issues one atomic gNMI `SetRequest`
    (`delete`/`replace`/`update`); `:post_backup` performs gNMI `Get(CONFIG)`;
    `:rolling_back` issues one atomic gNMI `SetRequest` (`replace`/`delete`)
    restoring the captured pre-backup `JSON_IETF` subtree(s).
  - Add API-first pre-execution dry-run preview for both scripts
    (`POST /api/v1/ncm/scripts/:id/preview`) and diagnostics
    (`POST /api/v1/ncm/diagnostics/:id/preview`) rendering compiled paths and
    `JSON_IETF` payloads with `secret: true` variables redacted.
- **Pure-Go gNMI Driver in `serviceradar-ncm-chasm` (Zero Python)**:
  - Extend `serviceradar-ncm-chasm` (introduced by Proposal 2) with a native
    Go gNMI client driver (`github.com/openconfig/gnmi/proto/gnmi`, zero
    Python) implementing `Capabilities`, `Get` (`JSON_IETF`), and atomic `Set`
    (`JSON_IETF`) over gRPC with verified TLS/mTLS (`mtls` / `tls` only) and
    credential metadata, reusing `record-return:v1` (`<= 64 KiB`) and chunked
    `record-relay:v1` (`<= 256 KiB`), preserving multi-notification `origin`,
    `prefix`, and `update.path` metadata alongside verbatim `json_ietf_val`
    bytes, and never auto-retrying mutating `Set` RPCs on disconnect/timeout.
  - Add in-process fake gNMI gRPC server unit tests covering `Capabilities`,
    `Get` (including multi-notification prefix/update path preservation),
    atomic `Set`, rollback `Replace`, TLS/mTLS, metadata auth, secret
    redaction, and chunked relay framing.
- **Rust Downparser v3 (`rust/network-config-downparser` + `network_config_nif`)**:
  - Add deterministic `JSON_IETF`/YANG canonicalization (sorted object keys
    paired with canonical `(origin, resolved_path)` tuples) so SHA-256
    `content_hash` ignores key-order jitter while preventing collisions across
    distinct scoped paths returning identical JSON values, leaving stored
    `body` verbatim.
  - Add structured YANG subtree decomposition into
    `platform.network_config_stanzas` with canonical `yang_path` (combining
    `origin`, `prefix`, and `update.path`) and extracted facts for
    `openconfig-interfaces`, `openconfig-network-instance`,
    `openconfig-acl`, and `openconfig-system`, preserving
    `platform.network_config_interface_facts`.
  - Add semantic JSON/YANG path diff (`added`/`removed`/`changed` leaf paths)
    alongside line-anchored unified diff with inline word highlights.
  - Add YANG-path/JSON-value compliance assertions alongside CLI regex/stanza
    assertions in the unified compliance evaluator.
- **API-First, NarrowScopes, SRQL, and Web-NG UI Parity**:
  - Extend `/api/v1/ncm/...` with `POST /api/v1/ncm/capabilities` (rejecting
    raw credentials), `POST /api/v1/ncm/scripts/:id/preview` and
    `POST /api/v1/ncm/diagnostics/:id/preview` (redacting `secret: true`
    variables), and `config_format` / `transport_used` (supporting
    `ssh | telnet | gnmi | unknown`) / `yang_path` filters on revisions,
    stanzas, captures, and search endpoints.
  - Register new routes in `ServiceRadarWebNGWeb.Auth.NarrowScopes`
    (`ncm.read` for script and diagnostic previews; `ncm.operate` for
    capabilities probe) with positive and negative scope tests.
  - Extend SRQL entities `in:network_config_revisions` (alias
    `in:config_revisions`) and `in:network_config_stanzas` (alias
    `in:config_stanzas`) to project and filter `config_format`,
    `transport_used` (including `unknown`), `yang_models`, `scope_paths`, and
    `yang_path`.
  - Upgrade Web-NG LiveView UI (pure Tailwind v4 + `sr-*` tokens, zero
    daisyUI) with transport/format badges (`gNMI / YANG`, `SSH / Chasm`,
    `Telnet / Chasm`, and `Unknown / Legacy` when provenance is `NULL`),
    collapsible JSON/YANG tree viewer, semantic path diff toggle, unified
    Script/Diagnostic authoring mode switch (`CLI Template` / `gNMI YANG` /
    `Dual Mixed-Fleet`) with interactive op/path editor and API-backed live
    redacted preview, and a Device gNMI Capabilities / YANG Models inspector
    panel displaying `CapabilityResponse` fields separately from control-plane
    `Config Eligibility` status.

## Impact

- Affected specs: `network-config-management` (extends pending
  `add-chasm-network-config-management` and the NCM Durable Execution
  prerequisite with additive requirements)
- Affected code (after prerequisite proposals land):
  - `elixir/serviceradar_core/priv/repo/migrations/` (additive columns and
    indexes on `network_config_profiles`, `network_config_revisions`,
    `network_config_captures`, `network_config_stanzas`, `ncm_scripts`,
    `ncm_diagnostics`, `ncm_execution_targets`)
  - `elixir/serviceradar_core/lib/serviceradar/network_config/` (`profile.ex`,
    `revision.ex`, `capture.ex`, `stanza.ex`, `script.ex`, `diagnostic.ex`,
    `ncm_execution_target.ex`, `chasm_compiler.ex`, `gnmi_compiler.ex`,
    `orchestrator.ex`, `ingest.ex`, `diff.ex`, `compliance.ex`, `native.ex`,
    `downparser.ex`, `search.ex`, `relay_consumer.ex`)
  - `elixir/serviceradar_core/lib/serviceradar/credentials/native_descriptors.ex`
    (add `gnmi_config` purpose to `gnmi/0` alongside `gnmi_subscribe`, and
    register profile credential usage in guarded deletion inventory)
  - `go.mod`, `MODULE.bazel`, `serviceradar-ncm-chasm` add-on directory
    (`gnmi.go`, `gnmi_test.go`, `executor.go`, `spool.go`, `main.go`,
    `BUILD.bazel`)
  - `rust/network-config-downparser/` (`yang.rs`, `diff.rs`, `compliance.rs`,
    `normalize.rs`, `lib.rs`) and
    `elixir/serviceradar_core/native/network_config_nif/`
  - `rust/srql/src/query/ncm.rs` and SRQL catalog metadata
  - `elixir/web-ng/lib/serviceradar_web_ng/ncm.ex`,
    `elixir/web-ng/lib/serviceradar_web_ng_web/controllers/api/ncm_controller.ex`,
    `router.ex`, `auth/narrow_scopes.ex`, `live/ncm_live/`, and
    `live/device_live/`
- Security / credentials: zero Python; zero Kubernetes/Vault/Helm/env secrets
  for device access; verified TLS/mTLS only (`mtls` / `tls`); dedicated
  `gnmi_config` credential purpose; verbatim `body` preserved in CNPG with
  `sensitive? true` and explicit RBAC; `secret: true` runtime variables
  encrypted via `AshCloak` and redacted in previews, traces, and
  `AshPaperTrail` snapshots.
