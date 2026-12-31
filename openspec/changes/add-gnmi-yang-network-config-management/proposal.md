# Change: Add gNMI / OpenConfig / YANG Network Configuration Management

## Why

Proposal 2 (`add-chasm-network-config-management`) established ServiceRadar's
pure-Go Chasm-backed NCM platform for legacy interactive CLI equipment
(SSH/Telnet backups, verbatim CNPG storage, stanza decomposition, BM25 search,
parameterized CLI scripts/diagnostics, `AshStateMachine` + `AshOban` durable
rollouts, compliance packs, API, SRQL, and LiveView UI). Modern network
operating systems (Arista EOS, Nokia SR Linux, Cisco IOS-XR, SONiC, Cumulus)
expose model-driven configuration over gNMI (`Capabilities`, `Get`, atomic
`Set`) using OpenConfig/YANG and `JSON_IETF`, which eliminates fragile
screen-scraping, provides typed atomic updates and subtree rollbacks, and
enables clean semantic diffs. Extending NCM to support both legacy CLI (Chasm
SSH/Telnet) and modern gNMI/YANG behind one unified schema, durable rollout
engine, credential model, downparser, API, SRQL surface, and UI lets operators
manage mixed-vendor fleets in a single workflow with zero Python.

## What Changes

- **Unified multi-transport and config-format schema**:
  - Extend `platform.network_config_profiles.transport` to
    `'ssh' | 'telnet' | 'gnmi' | 'auto'`. In `'auto'` mode, Core prefers
    `'gnmi'` when a device has verified gNMI `Capabilities` supporting a
    writable config encoding (integrating with DPI `gnmi.candidate` detection
    and the existing `POST /api/v1/gnmi/capabilities/probe` /
    `capabilities_cache` pipeline) and falls back to Chasm `'ssh'` for legacy
    devices.
  - Add gNMI profile columns: `gnmi_encoding` (`json_ietf | json | ascii`),
    `gnmi_origin` (`openconfig | "" | vendor`), `gnmi_paths` (config roots,
    default `["/"]`), `gnmi_tls_mode`
    (`mtls | tls | tls_insecure_skip_verify | insecure`), `gnmi_port`
    (nullable override, defaulting to `6030` or `9339` by vendor/capability
    record), and `gnmi_server_name` (optional TLS SNI override), using ONLY
    unified CNPG credentials (`platform.network_credential_secrets` /
    `platform.network_credential_rules`).
  - Extend `platform.network_config_revisions` with `config_format`
    (`cli_text | yang_json_ietf | yang_json | yang_xml`), `transport_used`
    (`ssh | telnet | gnmi`), and `yang_models` (`jsonb` array of
    `{name, organization, version}` from gNMI `Capabilities`). Stored `body`
    remains 100% verbatim (no scrubbing, `sensitive? true`, strict
    `ncm.configs.view` RBAC).
  - Extend `platform.network_config_stanzas` with nullable `yang_path`
    (canonical OpenConfig/YANG path such as
    `/interfaces/interface[name=Ethernet1]`) and `config_format`, unifying CLI
    stanzas and YANG subtrees under one table, one BM25
    (`text_config = 'simple'`) / `tsvector` / `pg_trgm` / SRQL search surface,
    and one compliance engine.
- **Unified Scripts, Diagnostics, and Dual Mixed-Fleet Mode**:
  - Extend `platform.ncm_scripts` with `execution_kind`
    (`cli_chasm | gnmi_set | dual`) and `gnmi_operations` (`jsonb` array of
    `{op: "update" | "replace" | "delete", origin, path, encoding, value_template}`),
    sharing the existing typed `variables` schema (`name`, `type`, `default`,
    `required`, `secret`) and `AshCloak` secret encryption.
  - Enforce JSON-type-safe variable interpolation for `gnmi_set` payloads
    (strict typed coercion for `integer`, `boolean`, `ipv4`, `cidr`, `string`,
    and `secret`, plus gNMI/RFC 7951 path key escaping) to prevent JSON and
    path injection.
  - Extend `platform.ncm_diagnostics` with `execution_kind`
    (`cli_chasm | gnmi_get | dual`), `gnmi_paths`, `gnmi_data_type`
    (`CONFIG | STATE | OPERATIONAL | ALL`), and `gnmi_encoding`.
  - Support `dual` mode so a single Script or Diagnostic executes across a
    mixed-vendor fleet (e.g., legacy Cisco IOS via Chasm SSH alongside Arista
    EOS / Nokia SR Linux / IOS-XR / SONiC via gNMI/YANG) inside one durable
    `NcmExecution`, resolving transport and payload per `NcmExecutionTarget`.
- **Atomic gNMI Execution, Dry-Run Preview, and Rollback**:
  - Reuse `NcmExecution` and `NcmExecutionTarget` durable checkpoints
    (`:pending -> :pre_backup -> :executing -> :post_backup -> :verifying -> :completed`,
    `:rolling_back -> :rolled_back | :rollback_failed`, `:failed`) correlated
    by deterministic `return_id`.
  - For gNMI targets: `:pre_backup` performs gNMI `Get(CONFIG)` for target
    root/subtrees; `:executing` issues one atomic gNMI `SetRequest`
    (`delete`/`replace`/`update`); `:post_backup` performs gNMI `Get(CONFIG)`;
    `:rolling_back` issues an atomic gNMI `SetRequest(replace)` restoring the
    captured pre-backup `JSON_IETF` subtree(s).
  - Add pre-execution dry-run preview rendering interpolated gNMI `SetRequest`
    paths and `JSON_IETF` values with `secret: true` variables redacted.
- **Pure-Go gNMI Driver in `serviceradar-ncm-chasm` (Zero Python)**:
  - Extend `go/cmd/serviceradar-ncm-chasm/` with a native Go gNMI client
    driver (`github.com/openconfig/gnmi/proto/gnmi`, zero Python) implementing
    `Capabilities`, `Get`, and atomic `Set` over gRPC with TLS/mTLS and
    credential metadata, reusing `record-return:v1` (`<= 64 KiB`) and chunked
    `record-relay:v1` (`<= 256 KiB`).
  - Add `in-process` fake gNMI gRPC server unit tests covering `Capabilities`,
    `Get`, atomic `Set`, rollback `Replace`, TLS/mTLS, metadata auth, secret
    redaction, and chunked relay framing.
- **Rust Downparser v3 (`rust/network-config-downparser` + `network_config_nif`)**:
  - Add deterministic `JSON_IETF`/YANG canonicalization (sorted object keys)
    for stable SHA-256 `content_hash` and noise-free diffs.
  - Add structured YANG subtree decomposition into
    `platform.network_config_stanzas` with canonical `yang_path` and extracted
    facts for `openconfig-interfaces`, `openconfig-network-instance`,
    `openconfig-acl`, and `openconfig-system`, preserving
    `platform.network_config_interface_facts`.
  - Add semantic JSON/YANG path diff (`added`/`removed`/`changed` leaf paths)
    alongside line-anchored unified diff with inline word highlights.
  - Add YANG-path/JSON-value compliance assertions alongside CLI regex/stanza
    assertions in the unified compliance evaluator.
- **API-First, NarrowScopes, SRQL, and Web-NG UI Parity**:
  - Extend `/api/v1/ncm/...` with `POST /api/v1/ncm/capabilities` (rejecting
    raw credentials), `POST /api/v1/ncm/scripts/:id/preview` (redacting
    `secret: true` variables), and `config_format` / `transport_used` /
    `yang_path` filters on revisions, stanzas, captures, and search endpoints.
  - Register new routes in `ServiceRadarWebNGWeb.Auth.NarrowScopes`
    (`ncm.read`, `ncm.operate`, `ncm.restore`) with positive and negative
    scope tests.
  - Extend SRQL entities `in:network_config_revisions` (alias
    `in:config_revisions`) and `in:network_config_stanzas` (alias
    `in:config_stanzas`) to project and filter `config_format`,
    `transport_used`, `yang_models`, and `yang_path`.
  - Upgrade Web-NG LiveView UI (pure Tailwind v4 + `sr-*` tokens, zero
    daisyUI) with transport/format badges (`gNMI / YANG`, `SSH / Chasm`,
    `Telnet / Chasm`), collapsible JSON/YANG tree viewer, semantic path diff
    toggle, unified Script/Diagnostic authoring mode switch (`CLI Template` /
    `gNMI YANG` / `Dual Mixed-Fleet`) with interactive op editor and live
    preview, and a Device gNMI Capabilities / YANG Models inspector panel.

## Impact

- Affected specs: `network-config-management` (extends pending
  `add-chasm-network-config-management` capability with additive requirements)
- Affected code:
  - `elixir/serviceradar_core/priv/repo/migrations/` (additive columns and
    indexes on `network_config_profiles`, `network_config_revisions`,
    `network_config_stanzas`, `ncm_scripts`, `ncm_diagnostics`,
    `ncm_execution_targets`)
  - `elixir/serviceradar_core/lib/serviceradar/network_config/` (`profile.ex`,
    `revision.ex`, `stanza.ex`, `script.ex`, `diagnostic.ex`,
    `ncm_execution_target.ex`, `chasm_compiler.ex`, `gnmi_compiler.ex`,
    `orchestrator.ex`, `ingest.ex`, `diff.ex`, `compliance.ex`, `native.ex`,
    `downparser.ex`, `search.ex`, `relay_consumer.ex`)
  - `elixir/serviceradar_core/lib/serviceradar/credentials/` (reuse existing
    `gnmi` provider descriptor and rules; add `gnmi_config` purpose if needed
    and register profile FK usage in guarded deletion inventory)
  - `go.mod`, `MODULE.bazel`, `go/cmd/serviceradar-ncm-chasm/` (`gnmi.go`,
    `gnmi_test.go`, `executor.go`, `spool.go`, `main.go`, `BUILD.bazel`)
  - `rust/network-config-downparser/` (`yang.rs`, `diff.rs`, `compliance.rs`,
    `normalize.rs`, `lib.rs`) and
    `elixir/serviceradar_core/native/network_config_nif/`
  - `rust/srql/src/query/ncm.rs` and SRQL catalog metadata
  - `elixir/web-ng/lib/serviceradar_web_ng/ncm.ex`,
    `elixir/web-ng/lib/serviceradar_web_ng_web/controllers/api/ncm_controller.ex`,
    `router.ex`, `auth/narrow_scopes.ex`, `live/ncm_live/`, and
    `live/device_live/`
- Security / credentials: zero Python; zero Kubernetes/Vault/Helm/env secrets
  for device access; verbatim `body` preserved in CNPG with `sensitive? true`
  and explicit RBAC; `secret: true` runtime variables encrypted via `AshCloak`
  and redacted in previews, traces, and `AshPaperTrail` snapshots.
