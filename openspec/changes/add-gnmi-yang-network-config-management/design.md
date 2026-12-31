## Context

### Current State and Prerequisite Stack

Implementation of this proposal depends on an explicit three-layer foundation:

1. **Currently implemented on `staging`**:
   - `platform.network_config_revisions` (`ServiceRadar.NetworkConfig.Revision`,
     currently keyed by `(device_uid, content_hash)` with `config_kind` in
     `[:running, :startup]` and `body` marked `sensitive? true`).
   - `platform.network_config_interface_facts` populated by
     `rust/network-config-downparser` (`network_config_v1`) and Rustler NIF
     (`elixir/serviceradar_core/native/network_config_nif/`).
   - Separate telemetry gNMI stack (`add-gnmi-collector`) with passive DPI
     `gnmi.candidate` detection, `POST /api/v1/gnmi/capabilities/probe`
     (`GnmiCapabilitiesController`, which rejects raw credentials),
     `GnmiTargetAssignment.capabilities_cache`, and unified CNPG `gnmi`
     credential descriptor in
     `ServiceRadar.Credentials.NativeDescriptors.gnmi/0` (`username_password`
     and `client_certificate` auth methods, currently carrying only the
     `gnmi_subscribe` purpose).
2. **Pending Prerequisite 1 -- Proposal 2 (`add-chasm-network-config-management`)**:
   - Not yet implemented on `staging`; its pending proposal defines:
     `platform.network_config_profiles`, `platform.network_config_captures`,
     `platform.network_config_stanzas`, `(device_uid, config_kind, content_hash)`
     revision identity, `platform.network_config_compliance_packs`,
     `platform.network_config_compliance_results`, the pure-Go `agent-sidecar`
     native add-on `serviceradar-ncm-chasm` (`addons/ncm-chasm/` /
     `go/cmd/addons/ncm-chasm/`, embedding `github.com/google/chasm/go` over
     `record-return:v1 <= 64 KiB` on `addons.returns.ncm.v1` and chunked
     `record-relay:v1 <= 256 KiB` on `addons.records.ncm.v1`), Rust downparser
     `network_config_v2`, NCM HTTP APIs, SRQL entities, and Config Backups
     LiveView UI. Proposal 2 covers read-only SSH capture only and explicitly
     defers write-mode push, scripts, diagnostics, and durable executions.
3. **Pending Prerequisite 2 -- NCM Durable Execution Foundation (unmerged
   prerequisite proposal/branch required prior to implementing this change)**:
   - Introduces Chasm Telnet support, `platform.ncm_scripts`,
     `platform.ncm_diagnostics`, `platform.ncm_executions`
     (`AshStateMachine`, `AshPaperTrail.Resource`, `AshCloak`),
     `platform.ncm_execution_targets` (`AshStateMachine`, `AshOban`),
     `ChasmCompiler`, `Orchestrator`, `RelayConsumer`, `/api/v1/ncm/...`
     execution routes, `NarrowScopes` (`ncm.read`, `ncm.operate`,
     `ncm.restore`), `rust/srql/src/query/ncm.rs`, and `live/ncm_live/`.
   - All additive schema migrations and code extensions in this proposal
     (`add-gnmi-yang-network-config-management`) are blocked until both
     Proposal 2 and the NCM Durable Execution Foundation are merged.

Note: root `go.mod` does not yet include `github.com/openconfig/gnmi`, so this
change adds `github.com/openconfig/gnmi/proto/gnmi` (plus
`google.golang.org/grpc` if not already transitive at the needed version)
through the repo's Go/Bazel dependency workflow.

## Goals / Non-Goals

- Goals:
  - Unify legacy CLI (Chasm SSH/Telnet) and modern model-driven (gNMI
    `Capabilities`/`Get`/`Set` with OpenConfig/YANG and `JSON_IETF`) NCM under
    one schema, one durable rollout engine, one verbatim revision/stanza store,
    one search/compliance surface, and one UI.
  - Enable `dual` mode scripts and diagnostics that target mixed-vendor fleets
    (legacy IOS + modern EOS/SR Linux/IOS-XR/SONiC) in a single
    `NcmExecution`.
  - Keep `serviceradar-ncm-chasm` 100% pure Go (zero Python) and keep all
    device credentials exclusively in unified CNPG
    `platform.network_credential_secrets` /
    `platform.network_credential_rules` with a dedicated `gnmi_config` purpose.
  - Guarantee atomic gNMI changes, path-preserving verbatim subtree pre-backup,
    pre-dispatch `<= 64 KiB` rollback verification, crash-safe durable
    dispatch fencing with read-only reconciliation (never blindly re-issuing
    mutating `SetRequest`s), and atomic `SetRequest` (`replace`/`delete`)
    rollback.
  - Prevent JSON and YANG path injection via strict JSON-type-safe variable
    interpolation, static YANG element names, and RFC 7951 path key escaping.
- Non-Goals:
  - Replacing `rust/gnmi-collector` streaming telemetry subscriptions (telemetry
    remains on JetStream via `add-gnmi-collector`).
  - Supporting non-`JSON_IETF` gNMI encodings, XML config storage, or
    plaintext / unverified TLS transport modes.
  - Adding Python runtimes, `pygnmi`, or external gNMI daemons/sidecars.
  - Scrubbing stored configuration bodies in CNPG (bodies stay verbatim and
    RBAC-gated).
  - Direct writes from collectors or add-ons to CNPG or NATS.

## Decisions

### Decision 1: Extend Prerequisite NCM Tables Rather Than Creating Parallel gNMI Tables
Once Prerequisites 1 and 2 have landed, extend:
- `platform.network_config_profiles`:
  - Expand `transport` check constraint to
    `('ssh', 'telnet', 'gnmi', 'auto')` (default `'ssh'` for backward
    compatibility).
  - Add `gnmi_encoding text NOT NULL DEFAULT 'json_ietf' CHECK (gnmi_encoding IN ('json_ietf'))`.
  - Add `gnmi_origin text NOT NULL DEFAULT 'openconfig'`.
  - Add `gnmi_paths text[] NOT NULL DEFAULT ARRAY['/']::text[]`.
  - Add `gnmi_tls_mode text NOT NULL DEFAULT 'mtls' CHECK (gnmi_tls_mode IN ('mtls', 'tls'))`.
  - Add `gnmi_port integer` (nullable; resolved per target from explicit
    profile port, cached gNMI capability port, or vendor default `6030`
    Arista EOS / `9339` Nokia SR Linux & SONiC / `57400` IOS-XR).
  - Add `gnmi_server_name text` (nullable TLS SNI override).
  - Add `gnmi_write_enabled boolean NOT NULL DEFAULT false` (explicit
    control-plane authorization required before `'auto'` or `'gnmi'` may
    dispatch mutating `gnmi_set` or `restore` operations).
- `platform.network_config_revisions`:
  - Extend `config_kind` constraint to `('running', 'startup', 'scoped_gnmi')`
    so subtree-scoped `:pre_backup` / `:post_backup` gNMI captures never
    masquerade as full-device `latest_for_device(:running)` revisions.
  - Add `config_format text NOT NULL DEFAULT 'cli_text' CHECK (config_format IN ('cli_text', 'yang_json_ietf'))`.
  - Add nullable `transport_used text CHECK (transport_used IS NULL OR transport_used IN ('ssh', 'telnet', 'gnmi'))`
    with NO default value: pre-existing historical rows retain `NULL`
    (unknown provenance) rather than being mislabeled `'ssh'`. On newly
    created revisions, `transport_used` records the transport that first
    introduced the revision and is never overwritten when a later capture over
    another transport reuses the content-addressed row.
  - Add `yang_models jsonb NOT NULL DEFAULT '[]'::jsonb` storing
    `[{"name": "...", "organization": "...", "version": "..."}]` captured
    from gNMI `CapabilityResponse.supported_models`.
  - Add `scope_paths jsonb NOT NULL DEFAULT '[]'::jsonb` storing the sorted
    requested/captured `[{"origin": "...", "path": "..."}]` targets for
    `yang_json_ietf` revisions.
  - Keep unique identity `(device_uid, config_kind, content_hash)` and
    verbatim `body` with existing BM25 (`text_config = 'simple'`),
    `tsvector('simple', body)` GIN, and `pg_trgm` GIN indexes. For
    `yang_json_ietf`, `content_hash` incorporates canonical
    `(origin, resolved_path)` alongside canonicalized JSON values (see
    Decision 6), preventing collisions across distinct scoped paths.
- `platform.network_config_captures`:
  - Add nullable `transport_used text CHECK (transport_used IS NULL OR transport_used IN ('ssh', 'telnet', 'gnmi'))`
    with NO default value (historical rows remain `NULL` / unknown provenance)
    and `config_format text NOT NULL DEFAULT 'cli_text' CHECK (config_format IN ('cli_text', 'yang_json_ietf'))`.
  - Every new chronological capture event records the exact `transport_used`
    for that capture, so an identical config captured first over `ssh` and
    later over `gnmi` (or `telnet`) accurately reports each capture's own
    transport even while referencing the same content-addressed revision.
- `platform.network_config_stanzas`:
  - Add `yang_path text` (nullable canonical OpenConfig/YANG path, e.g.
    `/interfaces/interface[name=Ethernet1]`), indexed by
    `(device_uid, yang_path) WHERE yang_path IS NOT NULL`.
  - Add `config_format text NOT NULL DEFAULT 'cli_text' CHECK (config_format IN ('cli_text', 'yang_json_ietf'))`.
  - For YANG stanzas, `stanza_kind` maps to normalized top-level domain
    (`interface`, `network_instance`, `acl`, `system`, `bgp`, `vlan`,
    `yang_subtree`), `stanza_key` holds the canonical key (e.g., `Ethernet1`
    or `default`), `parent_stanza_key` holds the parent container/module
    (e.g., `openconfig-interfaces` or `network-instance[name=default]`), and
    `yang_path` holds the full canonical XPath-like key path constructed from
    `origin`, `notification.prefix`, `update.path`, and traversed JSON nodes.
- `platform.ncm_scripts`:
  - Add `execution_kind text NOT NULL DEFAULT 'cli_chasm' CHECK (execution_kind IN ('cli_chasm', 'gnmi_set', 'dual'))`.
  - Add `gnmi_operations jsonb NOT NULL DEFAULT '[]'::jsonb` containing
    ordered operation objects:
    `{"op": "update"|"replace"|"delete", "origin": "openconfig", "path": "...", "encoding": "json_ietf", "value_template": ...}`.
  - Allow `cli_template` to be empty when `execution_kind = 'gnmi_set'`
    (enforce via check constraint: `cli_chasm` requires non-empty
    `cli_template`; `gnmi_set` requires non-empty `gnmi_operations`; `dual`
    requires both).
- `platform.ncm_diagnostics`:
  - Add `execution_kind text NOT NULL DEFAULT 'cli_chasm' CHECK (execution_kind IN ('cli_chasm', 'gnmi_get', 'dual'))`.
  - Add `gnmi_origin text NOT NULL DEFAULT 'openconfig'`.
  - Add `gnmi_paths text[] NOT NULL DEFAULT ARRAY[]::text[]`.
  - Add `gnmi_data_type text NOT NULL DEFAULT 'CONFIG' CHECK (gnmi_data_type IN ('CONFIG', 'STATE', 'OPERATIONAL', 'ALL'))`.
  - Add `gnmi_encoding text NOT NULL DEFAULT 'json_ietf' CHECK (gnmi_encoding IN ('json_ietf'))`.
  - Ensure `platform.ncm_diagnostics` carries the exact same typed `variables`
    jsonb column (`name`, `type`, `default`, `required`, `secret`) and
    `AshCloak` encrypted runtime secret variable flow on `NcmExecution` as
    `platform.ncm_scripts` (adding the `variables` column if the NCM Durable
    Execution prerequisite did not already define it on `ncm_diagnostics`).
  - Enforce corresponding non-empty check constraints by `execution_kind`
    (`cli_chasm` requires non-empty CLI commands; `gnmi_get` requires
    non-empty `gnmi_paths`; `dual` requires both).
- `platform.ncm_execution_targets`:
  - Add `transport_used text CHECK (transport_used IS NULL OR transport_used IN ('ssh', 'telnet', 'gnmi'))`,
    `config_format text CHECK (config_format IS NULL OR config_format IN ('cli_text', 'yang_json_ietf'))`,
    `rollback_paths jsonb NOT NULL DEFAULT '[]'::jsonb`,
    `dispatched_return_id text`,
    `dispatched_phase text CHECK (dispatched_phase IS NULL OR dispatched_phase IN ('executing', 'rolling_back'))`,
    `dispatched_at timestamptz`, and
    `reconciliation_snapshot_revision_id uuid REFERENCES platform.network_config_revisions(id)`
    so per-target execution state, rollback scope, and crash-safe mutating
    dispatch fences are durably persisted.
- Rationale: One set of tables gives operators one revision timeline, one
  search index, one stanza drift query, one compliance pack store, and one
  durable rollout monitor across both CLI and YANG fleets, while separating
  initial-revision provenance from per-capture provenance avoids mislabeling
  historical or multi-transport captures.
- Alternatives considered: Separate `gnmi_config_revisions` / `gnmi_scripts`
  tables (rejected: fragments RBAC, search, SRQL, compliance, and dual
  mixed-fleet rollouts).

### Decision 2: Dedicated `gnmi_config` Credential Purpose and Independent Config Eligibility in `auto` Resolution
- **Dedicated credential purpose (`gnmi_config`)**:
  - Extend `ServiceRadar.Credentials.NativeDescriptors.gnmi/0` from
    `"purposes" => ["gnmi_subscribe"]` to
    `"purposes" => ["gnmi_subscribe", "gnmi_config"]`.
  - Every NCM gNMI operation (`Capabilities` probe via `/api/v1/ncm/capabilities`,
    `Get`, and `Set`) MUST resolve credentials exclusively via a CNPG
    `platform.network_credential_rules` binding matching `provider: "gnmi"`
    AND `purpose: "gnmi_config"` (or an explicit typed direct credential
    reference on `network_config_profiles` tracked in the guarded-deletion
    inventory).
  - Rules bound solely to `purpose: "gnmi_subscribe"` MUST NOT authorize NCM
    gNMI reads or writes. A device matching only `gnmi_subscribe` is treated
    as having no NCM gNMI credential.
- **Why `CapabilityResponse` alone cannot prove configuration writability**:
  - Checked-in `gnmi.proto` (`CapabilityResponse`, lines 450-468) reports
    only `supported_models` (`name`, `organization`, `version`),
    `supported_encodings`, and `gNMI_version`. It has NO writability field; a
    read-only telemetry endpoint and a writable configuration endpoint return
    identical `CapabilityResponse` payloads.
- **Independent configuration eligibility model**:
  - Track device NCM gNMI eligibility separately from raw `CapabilityResponse`
    (persisted alongside the device's NCM capability/probe state):
    - `unverified`: no successful NCM `Get(CONFIG)` probe has been recorded
      (including devices seen only via passive DPI `gnmi.candidate` or
      telemetry-only `Capabilities`).
    - `read_verified`: a `Capabilities` probe confirmed `JSON_IETF` and
      matching `supported_models`, AND a read-only `Get(CONFIG)` probe using a
      `gnmi_config` credential succeeded against the configured root/target
      path.
    - `write_enabled`: `read_verified` holds AND the governing
      `network_config_profiles.gnmi_write_enabled` (or explicit per-device NCM
      override) authorizes gNMI configuration writes for the target.
- **Resolution order for `'auto'` profiles and `'dual'` execution targets**:
  1. Check for a matching unified CNPG `gnmi` credential rule with
     `purpose: "gnmi_config"` (if absent, gNMI is ineligible).
  2. Check verified gNMI capabilities (`capabilities_cache` / NCM capability
     record) confirming `JSON_IETF` in `supported_encodings` and at least one
     `supported_models` entry matching the profile/operation `gnmi_origin` or
     explicit model allowlist. If DPI reported
     `metadata.dpi["gnmi.candidate"]` and a `gnmi_config` credential exists
     but capabilities are absent or stale, Core may trigger a targeted
     read-only `Capabilities` + `Get(CONFIG)` eligibility probe before
     deciding.
  3. Check independent configuration eligibility for the requested operation:
     - For read operations (`backup`, `gnmi_get` diagnostic): select `'gnmi'`
       only when capability checks pass AND eligibility is `read_verified` (or
       `write_enabled`).
     - For write operations (`gnmi_set` script, `restore`): select `'gnmi'`
       only when capability checks pass AND eligibility is `write_enabled`.
  4. When eligibility is unknown or unmet (no `gnmi_config` rule, `JSON_IETF`
     unsupported, `unverified`, or `gnmi_write_enabled == false` on a write),
     `'auto'` / `'dual'` MUST NOT guess writability from `CapabilityResponse`:
     fall back to Chasm `'ssh'` if a matching SSH credential rule exists, or
     fail with an explicit `gnmi_eligibility_unknown` /
     `gnmi_write_not_eligible` error when no fallback exists.
- **Explicit transport rules**:
  - Explicit `transport: 'gnmi'` MUST NOT silently fall back to SSH. If
    `gnmi_config` credentials are missing, `JSON_IETF` is unsupported, the
    endpoint is unreachable, or a write is attempted without
    `gnmi_write_enabled: true`, fail fast with a clear error code
    (`no_matching_gnmi_config_credential`, `gnmi_write_not_eligible`,
    `gnmi_unreachable`).
  - Explicit `transport: 'ssh'` or `'telnet'` always uses Chasm CLI.
- **TLS security invariant**:
  - Only verified TLS (`tls`) and mTLS (`mtls`) are permitted for NCM gNMI
    connections. Plaintext and unverified TLS modes are forbidden and MUST be
    rejected even if a shared credential record carries a legacy
    `verify_tls: "false"` attribute.

### Decision 3: Pure-Go gNMI Driver Inside `serviceradar-ncm-chasm`
- Extend the `serviceradar-ncm-chasm` native add-on with `gnmi.go`
  implementing the `github.com/openconfig/gnmi/proto/gnmi` `GNMIClient`
  interface:
  - `Capabilities`: captures `supported_models` (`name`, `organization`,
    `version`), `supported_encodings`, and `gNMI_version`.
  - `Get`: sends `GetRequest` with typed `DataType` (`CONFIG`, `STATE`,
    `OPERATIONAL`, `ALL`), `Encoding: JSON_IETF`, and parsed `Path` elements
    (`origin` + `elem` list with unescaped key maps). Preserves EVERY returned
    `Notification` with its `prefix`, each `Update.path`, and the verbatim
    `json_ietf_val` bytes inside the `serviceradar.gnmi_config_snapshot.v1`
    JSON envelope (see Decision 6) so multi-path and multi-notification
    responses never lose path context or alter target bytes.
  - `Set`: sends ONE atomic `SetRequest` containing all ordered `delete`
    paths, `replace` updates (`TypedValue.JsonIetfVal`), and `update` updates
    (`TypedValue.JsonIetfVal`) in a single RPC. The add-on MUST NOT
    auto-retry a `Set` RPC on transport disconnect or timeout; instead it
    records the outcome keyed by `return_id` in memory/spool until relay
    delivery is acknowledged so reconnections never re-issue a committed
    mutation.
- Keep `record-return:v1` command intake (`<= 64 KiB`) and chunked
  `record-relay:v1` delivery (`<= 256 KiB` per frame, SHA-256 verified):
  - Extend `commandRequest` with optional `gnmi_encoding` (`"json_ietf"`),
    `gnmi_origin`, `gnmi_paths`, `gnmi_data_type`, `gnmi_tls_mode`
    (`"mtls" | "tls"`), `gnmi_server_name`, `gnmi_operations`,
    `client_cert_pem`, `client_key_pem`, and `ca_cert_pem` (ephemeral in RAM
    only, resolved from CNPG `network_credential_secrets` via `SecretBroker`
    at dispatch time; never written to disk).
  - Pre-dispatch size enforcement: Core serializes the complete
    `record-return:v1` command (including all envelope metadata, target
    fields, ephemeral credentials, and operations) and rejects commands
    exceeding `64 KiB` with `payload_too_large` before dispatch. When
    `rollback_on_failure` is true, Core also constructs and measures the
    complete serialized inverse rollback command (including envelope overhead)
    AFTER `:pre_backup` and BEFORE dispatching the forward `SetRequest`,
    aborting with `rollback_payload_too_large` if the inverse cannot fit
    within `64 KiB`.
  - Extend `relayChunk` (`serviceradar.ncm_record.v1`) with optional fields:
    `transport_used`, `config_format`, `yang_models`, `scope_paths`,
    `gnmi_version`, `supported_encodings`, `capabilities_json`. Existing CLI
    chunks omit them and remain backward compatible.
- Authentication metadata and TLS:
  - Attach `username` and `password` gRPC outgoing metadata only when provided
    from unified CNPG `gnmi_config` credentials.
  - Build verified `credentials.NewTLS` from CA/client cert+key PEMs for
    `mtls` and `tls` modes (`InsecureSkipVerify` is strictly `false`); never
    read certificates or passwords from env/disk/Vault.
  - Redact `password`, `client_key_pem`, and all `secret_variables` values
    from `trace_redacted` and error messages (mirroring `redactAllSecrets` in
    `executor.go`).
- Zero Python: no Python runtime, interpreter, or PyPI packages anywhere.

### Decision 4: JSON-Type-Safe Variable Interpolation & Path Key Escaping for Scripts and Diagnostics
- `ServiceRadar.NetworkConfig.GnmiCompiler` (sibling to `ChasmCompiler`)
  compiles BOTH `ncm_scripts` (`gnmi_set` operations) and `ncm_diagnostics`
  (`gnmi_get` requests). Both share `ChasmCompiler.validate_and_split_variables/2`,
  typed variable declarations (`string`, `integer`, `boolean`, `ipv4`, `cidr`,
  `secret`), and `AshCloak` encrypted storage for `secret: true` runtime
  variable values on `NcmExecution`.
- Two distinct interpolation rules prevent injection:
  1. **Typed JSON value interpolation** (`value_template` in `gnmi_set`
     operations):
     - `value_template` is stored as a structured JSON value (map, list,
       string, number, boolean, or null) -- NOT concatenated into raw JSON
       text.
     - Whole-value placeholders (`"$mtu"`, `"$enabled"`, `"$prefix"`) replace
       the JSON node with the native typed value: `integer` -> JSON integer,
       `boolean` -> JSON boolean, `string`/`ipv4`/`cidr`/`secret` -> properly
       JSON-encoded string via `Jason.encode!/1`.
     - Embedded string placeholders (e.g., `"uplink-$peer_name"`) interpolate
       only inside JSON string leaf values (never raw JSON structure) and
       reject non-scalar types.
     - After interpolation, validate the resulting payload is valid
       `JSON_IETF` JSON.
  2. **gNMI path key escaping** (`path` in `gnmi_set` operations and
     `gnmi_paths` in `gnmi_get` diagnostics):
     - Parse paths into structured `(origin, [{name, keys}])` segments.
     - Interpolated key values inside `[key=$var]` escape `\`, `]`, and
       control characters strictly according to gNMI path specification;
       reject newlines, NUL bytes, and unclosed brackets.
     - **Static element names and origin**: Disallow variable placeholders in
       YANG element names and `origin` completely. Element names and `origin`
       MUST be static literals in the authored script or diagnostic template;
       path interpolation is strictly limited to key values inside
       `[key=$var]`.
- Shared dry-run preview API:
  - Both `POST /api/v1/ncm/scripts/:id/preview` and
    `POST /api/v1/ncm/diagnostics/:id/preview` invoke the exact same compiler
    with `redact_secrets?: true`:
    - Script preview returns rendered CLI lines (for `cli_chasm` / `dual`)
      and/or compiled `gnmi_set` operations (`origin`, parsed `path`, `op`,
      `encoding: "json_ietf"`, and interpolated `JSON_IETF` value).
    - Diagnostic preview returns rendered CLI commands (for `cli_chasm` /
      `dual`) and/or compiled `gnmi_get` requests (`origin`, `gnmi_data_type`,
      `encoding: "json_ietf"`, and escaped `gnmi_paths`).
  - Every `secret: true` variable value is replaced by `"[REDACTED]"` in both
    previews. Previews NEVER create an `NcmExecution`, never dispatch to an
    add-on, and never write secret values to audit logs.

### Decision 5: Atomic gNMI Lifecycle, Pre-Dispatch Rollback Guard, and Ambiguous-Dispatch Reconciliation
- Extend `NcmExecution` and `NcmExecutionTarget` state machines from the NCM
  Durable Execution prerequisite:
  - `:pre_backup`: for gNMI targets executing a `script` or `restore`,
    dispatch `operation: "gnmi_get"` with `gnmi_data_type: "CONFIG"` and
    `encoding: "json_ietf"` scoped to target roots or affected operation
    parent subtrees recorded in `rollback_paths`. Store the captured verbatim
    `serviceradar.gnmi_config_snapshot.v1` envelope as `pre_revision_id` with
    `config_kind: :scoped_gnmi`, `config_format: "yang_json_ietf"`,
    `transport_used: "gnmi"`, and populated `scope_paths`.
  - **Pre-dispatch forward and rollback size verification** (between
    `:pre_backup` and `:executing`):
    - Serialize the full forward `gnmi_set` `record-return:v1` command
      (including envelope metadata, target fields, ephemeral credentials, and
      operations) and verify total bytes `<= 64 KiB` (fail with
      `payload_too_large` otherwise).
    - When `rollback_on_failure` is `true`, construct the exact inverse
      rollback `SetRequest` from `pre_revision_id` (`replace` for every
      pre-existing subtree in `rollback_paths`, `delete` for subtrees that did
      not exist pre-change) and serialize the complete rollback
      `record-return:v1` command including full dispatch envelope overhead.
      If the serialized inverse rollback command exceeds `64 KiB`, transition
      the target to `:failed` with `rollback_payload_too_large` and MUST NOT
      dispatch the forward `SetRequest`.
  - `:executing`:
    - Before publishing the forward `gnmi_set` command to `record-return:v1`,
      Core durably persists the dispatch fence on `ncm_execution_targets`:
      `dispatched_return_id` derived deterministically from
      `(execution_id, device_uid, "executing")` (never incremented per retry),
      `dispatched_phase: "executing"`, and `dispatched_at`.
    - Dispatch ONE atomic `operation: "gnmi_set"` carrying the ordered
      `delete`/`replace`/`update` operations in a single `SetRequest`.
  - `:post_backup`: dispatch `operation: "gnmi_get"` (`CONFIG`, `JSON_IETF`)
    on the same `rollback_paths` scope to capture `post_revision_id`
    (`config_kind: :scoped_gnmi`) and compute semantic path drift + unified
    diff.
  - `:verifying`: evaluate configured compliance packs against the post-change
    revision; if `rollback_on_failure` is true and verification fails, enter
    `:rolling_back`.
  - `:rolling_back`:
    - Persist the rollback dispatch fence (`dispatched_return_id` derived
      deterministically from `(execution_id, device_uid, "rolling_back")`,
      `dispatched_phase: "rolling_back"`, `dispatched_at`) before publishing.
    - Dispatch the pre-verified atomic `operation: "gnmi_set"` (`replace`/
      `delete` restoring `pre_revision_id` subtrees). Record `:rolled_back` on
      confirmed relay success or `:rollback_failed` on confirmed error.
- **Ambiguous-dispatch reconciliation on Core or add-on restart / timeout**:
  - A deterministic `return_id` alone correlates frames when the add-on is
    alive, but cannot by itself prove whether a device committed a `SetRequest`
    if Core or the add-on crashed after RPC transmission and before result
    persistence.
  - Therefore, whenever Core recovers or times out on a target that already
    has `dispatched_at IS NOT NULL` for `dispatched_phase` in
    `("executing", "rolling_back")` with no terminal relay result:
    1. Core MUST NOT re-dispatch the `gnmi_set` command and MUST NOT increment
       an attempt counter to mint a new `return_id` for that mutating phase.
    2. Core waits a bounded grace window for a late idempotent relay receipt
       matching `dispatched_return_id` (which the add-on re-delivers if it
       persisted the outcome before relay ack).
    3. If no terminal receipt arrives, Core issues a read-only reconciliation
       `gnmi_get` (`CONFIG`, `JSON_IETF`) on `rollback_paths`, stores the
       resulting revision in `reconciliation_snapshot_revision_id`, computes
       the semantic diff against the expected state, and transitions the
       target to `:indeterminate` (when `dispatched_phase == "executing"`) or
       `:rollback_failed` with `outcome_reason: "dispatch_outcome_indeterminate"`
       (when `dispatched_phase == "rolling_back"`). Operators inspect the
       attached reconciliation snapshot and explicitly choose any follow-up
       action; Core never silently re-applies a mutation or falsely reports
       `:completed` / `:rolled_back`.

### Decision 6: Scoped Verbatim Snapshot Envelope & Rust Downparser v3 (`network_config_v3`)
- **Verbatim multi-notification gNMI capture envelope**:
  - A multi-path gNMI `GetResponse` (`gnmi.proto:84-103, 430-435`) returns
    `repeated Notification`, each carrying its own `prefix` and
    `repeated Update` with relative `update.path` and `json_ietf_val`. Two
    scoped Gets on different paths (for example, two interfaces sharing the
    same description string) can return byte-identical `json_ietf_val` values.
  - To retain `origin`, `prefix`, and `update.path` without altering target
    bytes, `serviceradar-ncm-chasm` serializes `yang_json_ietf` captures as a
    `serviceradar.gnmi_config_snapshot.v1` JSON document stored verbatim in
    `platform.network_config_revisions.body`:
    - `schema`: `"serviceradar.gnmi_config_snapshot.v1"`
    - `data_type`: `"CONFIG"` (or diagnostic `DataType`)
    - `encoding`: `"JSON_IETF"`
    - `requested_paths`: ordered list of `{"origin", "path"}`
    - `updates`: ordered list of `{"origin", "prefix", "path", "val_json_ietf"}`
      where `val_json_ietf` holds the exact verbatim UTF-8 `json_ietf_val`
      text emitted by the target.
- **Extend `rust/network-config-downparser/` (`src/yang.rs`) and expose via
  `elixir/serviceradar_core/native/network_config_nif/`**:
  - **Path-inclusive deterministic canonicalization**: for `yang_json_ietf`,
    `normalize_for_hash` resolves each update's canonical `(origin,
    resolved_path)` (joining `notification.prefix` + `update.path` per gNMI
    Section 2.2.2 with RFC 7951 key escaping), parses `val_json_ietf` and
    recursively sorts all JSON object keys, sorts the `(origin,
    resolved_path, canonical_value)` tuples deterministically (alongside
    sorted `requested_paths` for empty responses), and computes SHA-256
    `content_hash`. Result:
    - Key-order jitter on the same `(origin, resolved_path)` yields the
      identical `content_hash` and zero semantic diff.
    - Identical JSON values captured from different paths (e.g., two
      interfaces with `"uplink"`) yield distinct `content_hash` values and
      distinct `yang_path` stanzas.
    - Stored `body` remains 100% verbatim.
  - **Structured YANG subtree decomposition**: anchor each update at its
    resolved `(origin, prefix + update.path)` and walk OpenConfig containers
    and keyed list entries to emit `ConfigStanza` rows with canonical
    `yang_path` and `config_format: "yang_json_ietf"`, extracting typed facts
    for:
    - `openconfig-interfaces`: `if_name`, `description`, `enabled` /
      `shutdown`, `mtu`, `ipv4_prefix`, `ipv6_prefix`, `vlan`, `vrf` (also
      emitted as `InterfaceFact` rows into
      `platform.network_config_interface_facts`).
    - `openconfig-network-instance`: network-instance name/type, BGP ASN,
      router ID, neighbor count/addresses, VLAN IDs.
    - `openconfig-acl`: ACL set name, type, rule count, sequence numbers.
    - `openconfig-system`: hostname, NTP servers, syslog/logging hosts, DNS
      servers.
  - **Semantic JSON/YANG path diff**: `diff_yang_json(from_snapshot,
    to_snapshot)` resolves each update's `(origin, prefix + update.path)` and
    computes deterministic leaf-path diffs returning `{path, change_type,
    old_value, new_value}` (`added` | `removed` | `changed`) alongside the
    existing line-anchored unified diff with inline word highlights.
  - **YANG-path compliance assertions**: extend `ComplianceRule` to support
    `match_kind: "yang_path_exists" | "yang_path_absent" | "yang_path_equals" | "yang_path_regex" | "yang_path_cidr"`
    with `yang_path` and expected JSON `value` (or pattern), evaluated in the
    same compliance engine alongside CLI `whole_line` / `literal` / `regex`
    rules.
- Parser version constant: `PARSER_VERSION_V3 = "network_config_v3"` for
  `yang_json_ietf`, preserving `network_config_v1` / `network_config_v2`
  compatibility.

### Decision 7: API-First, NarrowScopes, SRQL, and Web-NG UI
- HTTP/JSON endpoints under `/api/v1/ncm/...`:
  - `POST /api/v1/ncm/capabilities`: probe a device's gNMI `Capabilities`
    (and optional read-only `Get(CONFIG)` eligibility check) via
    `serviceradar-ncm-chasm` using unified CNPG `gnmi_config` credentials
    (rejects raw credential fields with HTTP 400
    `raw_credentials_not_allowed`, mirroring `GnmiCapabilitiesController`).
    Requires `ncm.diagnostics.run`.
  - `POST /api/v1/ncm/scripts/:id/preview`: compile and preview a script's
    rendered CLI lines and/or atomic gNMI `SetRequest` operations with
    `secret: true` variables redacted. Requires `ncm.configs.view`.
  - `POST /api/v1/ncm/diagnostics/:id/preview`: compile and preview a
    diagnostic's rendered CLI commands and/or compiled `gnmi_get` paths
    (`origin`, `gnmi_data_type`, `encoding: "json_ietf"`, escaped
    `gnmi_paths`) with `secret: true` variables redacted. Requires
    `ncm.configs.view`.
  - Extend `GET /api/v1/ncm/revisions`, `GET /api/v1/ncm/revisions/:id`,
    `GET /api/v1/ncm/captures`, `GET /api/v1/ncm/stanzas`, and
    `GET`/`POST /api/v1/ncm/search` with `config_format`
    (`cli_text | yang_json_ietf`), `transport_used`
    (`ssh | telnet | gnmi | unknown`), and `yang_path` query filters and JSON
    fields. Filtering by a specific transport matches only rows with that
    recorded transport (never `NULL`); `transport_used=unknown` matches rows
    with `transport_used IS NULL`. Captures endpoints return per-capture
    `transport_used`; revision endpoints return initial-capture
    `transport_used` (nullable).
  - Extend `POST`/`PATCH /api/v1/ncm/profiles`, `POST /api/v1/ncm/scripts`,
    `POST /api/v1/ncm/diagnostics` with the new gNMI fields (`gnmi_write_enabled`,
    `gnmi_origin`, `gnmi_paths`, `variables`, etc.).
  - Extend `GET /api/v1/ncm/diff` to include optional `mode=semantic|unified`
    returning semantic path diff entries when both revisions have
    `config_format: "yang_json_ietf"`.
- Register new routes in `ServiceRadarWebNGWeb.Auth.NarrowScopes`:
  - `ncm.read`: `POST /api/v1/ncm/scripts/:id/preview`,
    `POST /api/v1/ncm/diagnostics/:id/preview`
  - `ncm.operate`: `POST /api/v1/ncm/capabilities`
  - Add positive and negative scope coverage tests.
- Extend `rust/srql/src/query/ncm.rs`:
  - `in:network_config_revisions` (alias `in:config_revisions`): project and
    filter `config_format`, `transport_used` (supporting `ssh`, `telnet`,
    `gnmi`, and `unknown` for `IS NULL`), and project `yang_models` and
    `scope_paths`.
  - `in:network_config_stanzas` (alias `in:config_stanzas`): project and
    filter `config_format` and `yang_path` (including prefix match support).
  - Preserve `ncm.configs.view` RBAC gate before SQL execution.
- Web-NG LiveView UI (pure Tailwind v4 + `sr-*` tokens, zero daisyUI):
  - Transport and format badges: `gNMI / YANG` (`gnmi`), `SSH / Chasm`
    (`ssh`), `Telnet / Chasm` (`telnet`), and `Unknown / Legacy` when
    `transport_used` is `NULL`. Capture timelines display per-capture
    `capture.transport_used`; revision views display `revision.transport_used`.
  - Collapsible JSON/YANG tree viewer and `Semantic Path Diff` / `Raw Unified
    Diff` toggle inside Config Backups and Compare / Diff tabs.
  - Unified Script & Diagnostic editor with mode switch (`CLI Template` /
    `gNMI YANG` / `Dual Mixed-Fleet`), interactive YANG op/path editor
    (`op`: `update`/`replace`/`delete` + `origin` + static-element `path` +
    `JSON_IETF` value template for scripts; `origin` + `gnmi_data_type` +
    static-element `gnmi_paths` for diagnostics), shared typed variable panel,
    and API-backed live redacted preview pane calling
    `/api/v1/ncm/scripts/:id/preview` or
    `/api/v1/ncm/diagnostics/:id/preview`.
  - Device gNMI Capabilities / YANG Models inspector panel on Device Details
    Configs tab displaying captured `{name, organization, version}` models,
    `supported_encodings`, `gNMI_version`, the independent control-plane
    `Config Eligibility` badge (`Unverified`, `Read Verified`,
    `Write Enabled`), and `Probe Capabilities` action.

## Risks / Trade-offs

- **gNMI `SetRequest` or inverse rollback payload exceeding 64 KiB
  `record-return:v1` limit**:
  Mitigation: Scope rollback backups/restores to affected operation subtrees
  (`rollback_paths`), validate serialized forward command size before
  dispatch (`payload_too_large`), and when `rollback_on_failure` is true
  pre-construct and verify the full serialized inverse rollback command
  (including dispatch envelope overhead) AFTER `:pre_backup` and BEFORE
  dispatching the forward `SetRequest`, aborting with
  `rollback_payload_too_large` so a forward mutation is never issued when its
  promised rollback cannot be dispatched.
- **Ambiguous mutation outcome across Core/add-on crash or timeout**:
  Mitigation: Persist a durable dispatch fence (`dispatched_return_id`,
  `dispatched_phase`, `dispatched_at`) before sending any forward or rollback
  `SetRequest`, forbid blind retries or incremented retry IDs for mutating
  phases, wait a bounded grace window for idempotent relay replay, and
  reconcile via read-only `Get(CONFIG)` into an explicit `:indeterminate` (or
  `:rollback_failed`) outcome rather than re-issuing the mutation.
- **Vendor JSON_IETF dialect differences (OpenConfig vs native vendor modules)**:
  Mitigation: Support `gnmi_origin` (`openconfig`, `""`, or vendor string)
  strictly over `JSON_IETF`, preserve `val_json_ietf` verbatim inside the
  path-preserving snapshot envelope, and treat unknown modules gracefully as
  generic `yang_subtree` stanzas with canonical `yang_path`.
- **JSON/path injection via operator-supplied script or diagnostic variables**:
  Mitigation: Typed node-level JSON interpolation (no string splicing of raw
  JSON), strictly static YANG element names and `origin` (no variable
  placeholders outside `[key=$var]`), strict RFC 7951/gNMI path key escaping,
  and redaction of `secret: true` values in previews, traces, and
  `AshPaperTrail` audit records.
- **Read-only gNMI telemetry endpoints mistaken for writable config targets**:
  Mitigation: Require dedicated `gnmi_config` CNPG credential purpose,
  separate `CapabilityResponse` facts from independent control-plane
  `read_verified` / `write_enabled` eligibility, and fall back to Chasm `ssh`
  in `'auto'` mode (or fail fast in explicit `gnmi` mode) whenever eligibility
  is unknown.
- **Root `go.mod` missing `github.com/openconfig/gnmi`**:
  Mitigation: Add dependency via standard Go + Bazel dep update workflow and
  verify remote Bazel build (`--config=remote`).

## Migration Plan

0. Confirm Prerequisite 1 (`add-chasm-network-config-management`) and
   Prerequisite 2 (NCM Durable Execution Foundation) are merged on the target
   branch.
1. Add forward-only additive migration extending `network_config_profiles`,
   `network_config_revisions`, `network_config_captures`,
   `network_config_stanzas`, `ncm_scripts`, `ncm_diagnostics`, and
   `ncm_execution_targets`. Historical revision and capture rows keep
   `transport_used IS NULL` (unknown provenance) while `config_format`
   defaults to `'cli_text'` and `execution_kind` defaults to `'cli_chasm'`.
   Existing CLI rows require zero rewrites.
2. Add `gnmi_config` purpose to
   `ServiceRadar.Credentials.NativeDescriptors.gnmi/0` and register profile
   credential references in guarded-deletion checks.
3. Add `github.com/openconfig/gnmi` dependency and implement pure-Go gNMI
   driver in `serviceradar-ncm-chasm` with fake gNMI gRPC server tests.
4. Implement `rust/network-config-downparser` v3 (`yang.rs`, path-inclusive
   canonical hash, semantic diff, YANG compliance assertions) and expose via
   `network_config_nif`.
5. Update `serviceradar_core` Ash resources, add `GnmiCompiler` (for both
   scripts and diagnostics), extend `Orchestrator`, `Ingest`, `Diff`,
   `Compliance`, `Search`, and `RelayConsumer`.
6. Extend `rust/srql/src/query/ncm.rs`, `/api/v1/ncm/...` controller,
   `NarrowScopes`, and Web-NG LiveView UI.
7. Verify with synthetic fixtures only (`192.0.2.x`, `example.net`, ASNs
   `64496`-`64511`).

## Open Questions

- Should full-device gNMI `SetRequest(replace)` restore beyond 64 KiB use a
  chunked `record-return:v1` follow-up proposal or an object-store fetch
  handle? Current design scopes rollbacks to `rollback_paths` subtrees and
  verifies both forward and inverse rollback commands fit within `64 KiB`
  before issuing any forward mutation.
