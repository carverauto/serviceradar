## Context

ServiceRadar's Proposal 2 (`add-chasm-network-config-management`) implemented:
- `platform.network_config_profiles`, `platform.network_config_revisions`
  (keyed by `(device_uid, config_kind, content_hash)` with verbatim `body`),
  `platform.network_config_captures`, `platform.network_config_stanzas`,
  `platform.ncm_scripts`, `platform.ncm_diagnostics`,
  `platform.ncm_executions` (`AshStateMachine`, `AshPaperTrail.Resource`,
  `AshCloak`), `platform.ncm_execution_targets` (`AshStateMachine`, `AshOban`),
  `platform.network_config_compliance_packs`, and
  `platform.network_config_compliance_results`.
- Pure-Go `agent-sidecar` native add-on `serviceradar-ncm-chasm`
  (`go/cmd/serviceradar-ncm-chasm/`) embedding `github.com/google/chasm/go`
  over `record-return:v1` (`<= 64 KiB` on `addons.returns.ncm.v1`) and chunked
  `record-relay:v1` (`<= 256 KiB` on `addons.records.ncm.v1`, schema
  `serviceradar.ncm_record.v1`).
- Rust downparser `network_config_v2` (`rust/network-config-downparser/`) and
  Rustler NIF (`elixir/serviceradar_core/native/network_config_nif/`).
- RBAC-protected API `/api/v1/ncm/...`, `NarrowScopes` (`ncm.read`,
  `ncm.operate`, `ncm.restore`), SRQL entity handlers in
  `rust/srql/src/query/ncm.rs` (`network_config_revisions` / `config_revisions`,
  `network_config_stanzas` / `config_stanzas`, `network_config_compliance`,
  `ncm_executions`), and LiveView UI in `live/ncm_live/index.ex`.
- Separate telemetry gNMI stack (`add-gnmi-collector`) with DPI
  `gnmi.candidate` detection, `POST /api/v1/gnmi/capabilities/probe`
  (`GnmiCapabilitiesController`, which rejects raw credentials),
  `capabilities_cache`, and unified CNPG `gnmi` credential descriptors in
  `ServiceRadar.Credentials.NativeDescriptors.gnmi/0` (`username_password` and
  `client_certificate` auth methods).

Note: root `go.mod` does not yet include `github.com/openconfig/gnmi`, so this
change adds `github.com/openconfig/gnmi/proto/gnmi` (plus `google.golang.org/grpc`
if not already transitive at the needed version) through the repo's Go/Bazel
dependency workflow.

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
    `platform.network_credential_rules`.
  - Guarantee atomic gNMI changes, pre-backup subtree capture, deterministic
    `return_id` crash recovery, and atomic `SetRequest(replace)` rollback.
  - Prevent JSON and YANG path injection via strict JSON-type-safe variable
    interpolation and RFC 7951 path key escaping.
- Non-Goals:
  - Replacing `rust/gnmi-collector` streaming telemetry subscriptions (telemetry
    remains on JetStream via `add-gnmi-collector`).
  - Adding Python runtimes, `pygnmi`, or external gNMI daemons/sidecars.
  - Scrubbing stored configuration bodies in CNPG (bodies stay verbatim and
    RBAC-gated).
  - Direct writes from collectors or add-ons to CNPG or NATS.

## Decisions

### Decision 1: Extend Existing NCM Tables Rather Than Creating Parallel gNMI Tables
- Extend:
  - `platform.network_config_profiles`:
    - Expand `transport` check constraint to
      `('ssh', 'telnet', 'gnmi', 'auto')` (default `'ssh'` for backward
      compatibility).
    - Add `gnmi_encoding text NOT NULL DEFAULT 'json_ietf' CHECK (gnmi_encoding IN ('json_ietf', 'json', 'ascii'))`.
    - Add `gnmi_origin text NOT NULL DEFAULT 'openconfig'`.
    - Add `gnmi_paths text[] NOT NULL DEFAULT ARRAY['/']::text[]`.
    - Add `gnmi_tls_mode text NOT NULL DEFAULT 'mtls' CHECK (gnmi_tls_mode IN ('mtls', 'tls', 'tls_insecure_skip_verify', 'insecure'))`.
    - Add `gnmi_port integer` (nullable; resolved per target from explicit
      profile port, cached gNMI capability port, or vendor default `6030`
      Arista EOS / `9339` Nokia SR Linux & SONiC / `57400` IOS-XR).
    - Add `gnmi_server_name text` (nullable TLS SNI override).
  - `platform.network_config_revisions`:
    - Add `config_format text NOT NULL DEFAULT 'cli_text' CHECK (config_format IN ('cli_text', 'yang_json_ietf', 'yang_json', 'yang_xml'))`.
    - Add `transport_used text NOT NULL DEFAULT 'ssh' CHECK (transport_used IN ('ssh', 'telnet', 'gnmi'))`.
    - Add `yang_models jsonb NOT NULL DEFAULT '[]'::jsonb` storing
      `[{"name": "...", "organization": "...", "version": "..."}]` captured
      from gNMI `CapabilitiesResponse.supported_models`.
    - Keep unique identity `(device_uid, config_kind, content_hash)` and
      verbatim `body` with existing BM25 (`text_config = 'simple'`),
      `tsvector('simple', body)` GIN, and `pg_trgm` GIN indexes.
  - `platform.network_config_stanzas`:
    - Add `yang_path text` (nullable canonical OpenConfig/YANG path, e.g.
      `/interfaces/interface[name=Ethernet1]`), indexed by
      `(device_uid, yang_path) WHERE yang_path IS NOT NULL`.
    - Add `config_format text NOT NULL DEFAULT 'cli_text' CHECK (config_format IN ('cli_text', 'yang_json_ietf', 'yang_json', 'yang_xml'))`.
    - For YANG stanzas, `stanza_kind` maps to normalized top-level domain
      (`interface`, `network_instance`, `acl`, `system`, `bgp`, `vlan`,
      `yang_subtree`), `stanza_key` holds the canonical key (e.g., `Ethernet1`
      or `default`), `parent_stanza_key` holds the parent container/module
      (e.g., `openconfig-interfaces` or `network-instance[name=default]`), and
      `yang_path` holds the full canonical XPath-like key path.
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
    - Add `gnmi_paths text[] NOT NULL DEFAULT ARRAY[]::text[]`.
    - Add `gnmi_data_type text NOT NULL DEFAULT 'CONFIG' CHECK (gnmi_data_type IN ('CONFIG', 'STATE', 'OPERATIONAL', 'ALL'))`.
    - Add `gnmi_encoding text NOT NULL DEFAULT 'json_ietf' CHECK (gnmi_encoding IN ('json_ietf', 'json', 'ascii'))`.
    - Enforce corresponding non-empty check constraints by `execution_kind`.
  - `platform.ncm_execution_targets`:
    - Add `transport_used text CHECK (transport_used IS NULL OR transport_used IN ('ssh', 'telnet', 'gnmi'))`
      and `config_format text CHECK (config_format IS NULL OR config_format IN ('cli_text', 'yang_json_ietf', 'yang_json', 'yang_xml'))`
      and `rollback_paths jsonb NOT NULL DEFAULT '[]'::jsonb` so per-target
      execution state and rollback scope are explicitly recorded for mixed-fleet
      `dual` executions.
- Rationale: One set of tables gives operators one revision timeline, one
  search index, one stanza drift query, one compliance pack store, and one
  durable rollout monitor across both CLI and YANG fleets.
- Alternatives considered: Separate `gnmi_config_revisions` / `gnmi_scripts`
  tables (rejected: fragments RBAC, search, SRQL, compliance, and dual
  mixed-fleet rollouts).

### Decision 2: `auto` Transport Resolution Integrating DPI `gnmi.candidate` and Capabilities
- Resolution order for a profile or `dual` execution target when transport is
  `'auto'` (or `execution_kind == :dual`):
  1. Check the device's latest verified gNMI capabilities cache record
     (populated via `POST /api/v1/ncm/capabilities` or existing
     `POST /api/v1/gnmi/capabilities/probe` / `capabilities_cache`).
  2. Select `'gnmi'` if and only if capabilities confirm:
     - a supported encoding matching the profile (`JSON_IETF`, `JSON`, or
       `ASCII`),
     - at least one writable/configurable YANG model or explicitly allowed
       origin/path, and
     - a matching unified CNPG `gnmi` credential rule exists for the device
       (for `gnmi_tls_mode` and auth method).
  3. If DPI reported `metadata.dpi["gnmi.candidate"]` but capabilities are
     absent or stale, Core may trigger a targeted `Capabilities` probe (when
     credentials exist) before selecting transport.
  4. Otherwise fall back to Chasm `'ssh'` using the matching SSH credential
     rule.
- Explicit `transport: 'gnmi'` MUST NOT silently fall back to SSH (fail fast
  with a clear error so operators detect broken gNMI sessions). Explicit
  `transport: 'ssh'` or `'telnet'` always uses Chasm CLI.
- Security invariant: `gnmi_tls_mode: 'insecure'` or `'tls_insecure_skip_verify'`
  requires explicit operator opt-in on the profile and emits a warning badge
  in the UI and audit metadata.

### Decision 3: Pure-Go gNMI Driver Inside `serviceradar-ncm-chasm`
- Extend `go/cmd/serviceradar-ncm-chasm/` with `gnmi.go` implementing the
  `github.com/openconfig/gnmi/proto/gnmi` `GNMIClient` interface:
  - `Capabilities`: captures `supported_models` (`name`, `organization`,
    `version`), `supported_encodings`, and `gNMI_version`.
  - `Get`: sends `GetRequest` with typed `DataType` (`CONFIG`, `STATE`,
    `OPERATIONAL`, `ALL`), `Encoding` (`JSON_IETF`, `JSON`, `ASCII`), and
    parsed `Path` elements (`origin` + `elem` list with unescaped key maps).
  - `Set`: sends ONE atomic `SetRequest` containing all ordered `delete` paths,
    `replace` updates, and `update` updates in a single RPC.
- Keep `record-return:v1` command intake (`<= 64 KiB`) and chunked
  `record-relay:v1` delivery (`<= 256 KiB` per frame, SHA-256 verified):
  - Extend `commandRequest` with optional `gnmi_encoding`, `gnmi_origin`,
    `gnmi_paths`, `gnmi_data_type`, `gnmi_tls_mode`, `gnmi_server_name`,
    `gnmi_operations`, `client_cert_pem`, `client_key_pem`, and `ca_cert_pem`
    (ephemeral in RAM only, resolved from CNPG `network_credential_secrets`
    via `SecretBroker` at dispatch time; never written to disk).
  - Note: For large rollbacks (`SetRequest(replace)` restoring a captured
    `pre_revision_id` subtree) that would exceed the `64 KiB` `record-return:v1`
    envelope, Core MUST split/scope rollback strictly to the affected
    subtree paths recorded in `rollback_paths` and reject oversized payloads
    before dispatch with an explicit `payload_too_large` error (or in a follow-up
    add chunked return intake if full-config gNMI restore > 64 KiB is required).
    Let's document subtree-scoped restore and explicit size check so the
    `<= 64 KiB` `native-addon-data-capabilities` contract is never violated!
  - Extend `relayChunk` (`serviceradar.ncm_record.v1`) with optional fields:
    `transport_used`, `config_format`, `yang_models`, `gnmi_version`,
    `supported_encodings`, `capabilities_json`. Existing CLI chunks omit them
    and remain backward compatible.
- Authentication metadata and TLS:
  - Attach `username` and `password` gRPC outgoing metadata only when provided
    from unified CNPG credentials.
  - Build `credentials.NewTLS` from CA/client cert+key PEMs for `mtls` and
    `tls` modes; never read certificates or passwords from env/disk/Vault.
  - Redact `password`, `client_key_pem`, and all `secret_variables` values from
    `trace_redacted` and error messages (mirroring `redactAllSecrets` in
    `executor.go`).
- Zero Python: no Python runtime, interpreter, or PyPI packages anywhere.

### Decision 4: JSON-Type-Safe Variable Interpolation & Path Key Escaping
- `ServiceRadar.NetworkConfig.GnmiCompiler` (sibling to `ChasmCompiler`) shares
  `ChasmCompiler.validate_and_split_variables/2` and supports:
  `string`, `integer`, `boolean`, `ipv4`, `cidr`, `secret`.
- Two distinct interpolation rules prevent injection:
  1. **Typed JSON value interpolation** (`value_template`):
     - `value_template` is stored as a structured JSON value (map, list, string,
       number, boolean, or null) -- NOT concatenated into raw JSON text.
     - Whole-value placeholders (`"$mtu"`, `"$enabled"`, `"$prefix"`) replace
       the JSON node with the native typed value: `integer` -> JSON integer,
       `boolean` -> JSON boolean, `string`/`ipv4`/`cidr`/`secret` -> properly
       JSON-encoded string via `Jason.encode!/1`.
     - Embedded string placeholders (e.g., `"uplink-$peer_name"`) interpolate
       only inside JSON string leaf values (never raw JSON structure) and
       reject non-scalar types.
     - After interpolation, validate the resulting payload is valid JSON matching
       declared operation encoding (`JSON_IETF` requires `module:node` awareness
       when specified, or object/array/scalar).
  2. **gNMI path key escaping** (`path`):
     - Parse paths into structured `(origin, [{name, keys}])` segments.
     - Interpolated key values inside `[key=$var]` escape `\`, `]`, and
       control characters strictly according to gNMI path specification; reject
       newlines, NUL bytes, and unclosed brackets.
     - Disallow arbitrary placeholder injection into YANG element names unless
       matching `^[A-Za-z_][A-Za-z0-9_.:-]*$`.
- Dry-run preview (`POST /api/v1/ncm/scripts/:id/preview`) runs the exact same
  compiler with `redact_secrets?: true`, returning resolved `origin`, parsed
  `path`, `op`, `encoding`, and interpolated JSON value with every `secret: true`
  variable replaced by `"[REDACTED]"`. Preview NEVER creates an `NcmExecution`,
  never dispatches to an add-on, and never writes secret values to audit logs.

### Decision 5: Atomic gNMI Lifecycle in `AshStateMachine` + `AshOban`
- Reuse `NcmExecution` and `NcmExecutionTarget` state machines unchanged:
  - `:pre_backup`: for gNMI targets executing a `script` or `restore`, dispatch
    `operation: "gnmi_get"` with `gnmi_data_type: "CONFIG"` scoped to target
    roots (or affected operation parent subtrees recorded in `rollback_paths`).
    Store captured verbatim `JSON_IETF` as `pre_revision_id` with
    `config_format: "yang_json_ietf"` and `transport_used: "gnmi"`.
  - `:executing`: dispatch `operation: "gnmi_set"` carrying the ordered
    `delete`/`replace`/`update` operations inside a single atomic gNMI
    `SetRequest`, correlated by deterministic `return_id`.
  - `:post_backup`: dispatch `operation: "gnmi_get"` (`CONFIG`) to capture
    `post_revision_id` and compute semantic path drift + unified diff.
  - `:verifying`: evaluate configured compliance packs against the post-change
    revision; if `rollback_on_failure` is true and verification fails, enter
    `:rolling_back`.
  - `:rolling_back`: extract the captured pre-backup `JSON_IETF` subtree(s)
    from `pre_revision_id` for each path in `rollback_paths` (or emit `delete`
    for subtrees that did not exist pre-change) and dispatch one atomic
    `operation: "gnmi_set"` with `replace`/`delete` operations. Record
    `:rolled_back` on success or `:rollback_failed` on error.
- Crash recovery: deterministic `return_id` derived from
  `(execution_id, device_uid, phase, attempt)` ensures duplicate relay frames
  are idempotent and restarts never re-issue an already-dispatched `SetRequest`.

### Decision 6: Rust Downparser v3 (`network_config_v3`)
- Extend `rust/network-config-downparser/` with `src/yang.rs` and expose via
  `elixir/serviceradar_core/native/network_config_nif/`:
  - **Deterministic canonicalization**: recursively sort JSON object keys in
    `normalize_for_hash` for `yang_json_ietf` / `yang_json` so SHA-256
    `content_hash` ignores transport-level key ordering jitter while leaving
    stored `body` verbatim.
  - **Structured YANG subtree decomposition**: walk OpenConfig root containers
    and keyed list entries to emit `ConfigStanza` rows with `yang_path` and
    `config_format`, extracting typed facts for:
    - `openconfig-interfaces`: `if_name`, `description`, `enabled` / `shutdown`,
      `mtu`, `ipv4_prefix`, `ipv6_prefix`, `vlan`, `vrf` (also emitted as
      `InterfaceFact` rows into `platform.network_config_interface_facts`).
    - `openconfig-network-instance`: network-instance name/type, BGP ASN, router
      ID, neighbor count/addresses, VLAN IDs.
    - `openconfig-acl`: ACL set name, type, rule count, sequence numbers.
    - `openconfig-system`: hostname, NTP servers, syslog/logging hosts, DNS
      servers.
  - **Semantic JSON/YANG path diff**: `diff_yang_json(from_json, to_json)`
    computes deterministic leaf-path diffs returning `{path, change_type,
    old_value, new_value}` (`added` | `removed` | `changed`) alongside the
    existing line-anchored unified diff with inline word highlights.
  - **YANG-path compliance assertions**: extend `ComplianceRule` to support
    `match_kind: "yang_path_exists" | "yang_path_absent" | "yang_path_equals" | "yang_path_regex" | "yang_path_cidr"`
    with `yang_path` and expected JSON `value` (or pattern), evaluated in the
    same compliance engine alongside CLI `whole_line` / `literal` / `regex`
    rules.
- Parser version constant: `PARSER_VERSION_V3 = "network_config_v3"` for YANG
  formats, preserving `network_config_v1` / `network_config_v2` compatibility.

### Decision 7: API-First, NarrowScopes, SRQL, and Web-NG UI
- HTTP/JSON endpoints under `/api/v1/ncm/...`:
  - `POST /api/v1/ncm/capabilities`: probe a device's gNMI `Capabilities` via
    `serviceradar-ncm-chasm` using unified CNPG credentials (rejects raw
    credential fields with HTTP 400 `raw_credentials_not_allowed`, mirroring
    `GnmiCapabilitiesController`). Requires `ncm.diagnostics.run`.
  - `POST /api/v1/ncm/scripts/:id/preview`: compile and preview a script's
    rendered CLI lines and/or atomic gNMI `SetRequest` operations with
    `secret: true` variables redacted. Requires `ncm.configs.view`.
  - Extend `GET /api/v1/ncm/revisions`, `GET /api/v1/ncm/revisions/:id`,
    `GET /api/v1/ncm/captures`, `GET /api/v1/ncm/stanzas`, and
    `GET`/`POST /api/v1/ncm/search` with `config_format`, `transport_used`, and
    `yang_path` query filters and JSON fields.
  - Extend `POST`/`PATCH /api/v1/ncm/profiles`, `POST /api/v1/ncm/scripts`,
    `POST /api/v1/ncm/diagnostics` with the new gNMI fields.
  - Extend `GET /api/v1/ncm/diff` to include optional `mode=semantic|unified`
    returning semantic path diff entries when both revisions are YANG JSON
    formats.
- Register new routes in `ServiceRadarWebNGWeb.Auth.NarrowScopes`:
  - `ncm.read`: `POST /api/v1/ncm/scripts/:id/preview`
  - `ncm.operate`: `POST /api/v1/ncm/capabilities`
  - Add positive and negative scope coverage tests.
- Extend `rust/srql/src/query/ncm.rs`:
  - `in:network_config_revisions` (alias `in:config_revisions`): project and
    filter `config_format`, `transport_used`, and project `yang_models`.
  - `in:network_config_stanzas` (alias `in:config_stanzas`): project and filter
    `config_format` and `yang_path` (including prefix match support).
  - Preserve `ncm.configs.view` RBAC gate before SQL execution.
- Web-NG LiveView UI (pure Tailwind v4 + `sr-*` tokens, zero daisyUI):
  - Transport and format badges (`gNMI / YANG`, `SSH / Chasm`,
    `Telnet / Chasm`).
  - Collapsible JSON/YANG tree viewer and `Semantic Path Diff` / `Raw Unified
    Diff` toggle inside Config Backups and Compare / Diff tabs.
  - Unified Script & Diagnostic editor with mode switch (`CLI Template` /
    `gNMI YANG` / `Dual Mixed-Fleet`), interactive YANG operation rows (`op`:
    `update`/`replace`/`delete`, `origin`, `path`, `encoding`, JSON_IETF value
    template), typed variable panel, and live redacted preview pane.
  - Device gNMI Capabilities / YANG Models inspector panel on Device Details
    Configs tab displaying captured `{name, organization, version}` models,
    supported encodings, writable config status, and `Probe Capabilities`
    action.

## Risks / Trade-offs

- **gNMI `SetRequest` payload exceeding 64 KiB `record-return:v1` limit**:
  Mitigation: Scope rollback backups/restores to affected operation subtrees
  (`rollback_paths`), validate serialized command size before dispatch, and
  reject oversized commands with explicit `payload_too_large` rather than
  silently truncating config state.
- **Vendor JSON_IETF dialect differences (OpenConfig vs native vendor modules)**:
  Mitigation: Support `gnmi_origin` (`openconfig`, `""`, or vendor string) and
  `gnmi_encoding` (`json_ietf`, `json`, `ascii`), preserve `body` verbatim, and
  treat unknown modules gracefully as generic `yang_subtree` stanzas with
  canonical `yang_path`.
- **JSON/path injection via operator-supplied script variables**:
  Mitigation: Typed node-level JSON interpolation (no string splicing of raw
  JSON), strict RFC 7951/gNMI path key escaping, and redaction of `secret: true`
  values in previews, traces, and `AshPaperTrail` audit records.
- **Stale or incomplete capabilities cache in `auto` mode**:
  Mitigation: Require verified capabilities supporting writable config encoding
  plus matching CNPG `gnmi` credentials before selecting `gnmi`; otherwise fall
  back safely to Chasm `ssh` (never silently downgrading explicit `transport: "gnmi"`).
- **Root `go.mod` missing `github.com/openconfig/gnmi`**:
  Mitigation: Add dependency via standard Go + Bazel dep update workflow and
  verify remote Bazel build (`--config=remote`).

## Migration Plan

1. Add forward-only additive migration extending `network_config_profiles`,
   `network_config_revisions`, `network_config_stanzas`, `ncm_scripts`,
   `ncm_diagnostics`, and `ncm_execution_targets` with backward-compatible
   defaults (`ssh`, `cli_text`, `cli_chasm`). Existing CLI rows require zero
   rewrites.
2. Add `github.com/openconfig/gnmi` dependency and implement pure-Go gNMI
   driver in `go/cmd/serviceradar-ncm-chasm/` with fake gNMI gRPC server tests.
3. Implement `rust/network-config-downparser` v3 (`yang.rs`, canonical hash,
   semantic diff, YANG compliance assertions) and expose via
   `network_config_nif`.
4. Update `serviceradar_core` Ash resources, add `GnmiCompiler`, extend
   `Orchestrator`, `Ingest`, `Diff`, `Compliance`, `Search`, and
   `RelayConsumer`.
5. Extend `rust/srql/src/query/ncm.rs`, `/api/v1/ncm/...` controller,
   `NarrowScopes`, and Web-NG LiveView UI.
6. Verify with synthetic fixtures only (`192.0.2.x`, `example.net`, ASNs
   `64496`-`64511`).

## Open Questions

- Should full-device gNMI `SetRequest(replace)` restore beyond 64 KiB use a
  chunked `record-return:v1` follow-up proposal or an object-store fetch handle?
  Current design scopes rollbacks to `rollback_paths` subtrees and fails fast
  above 64 KiB.
- Should `gnmi_config` be added as a separate purpose alongside
  `gnmi_subscribe` in `ServiceRadar.Credentials.NativeDescriptors.gnmi/0` so
  operators can separate read-only telemetry credentials from read-write NCM
  config credentials? (Recommended before enabling fleet-wide `gnmi_set`.)
