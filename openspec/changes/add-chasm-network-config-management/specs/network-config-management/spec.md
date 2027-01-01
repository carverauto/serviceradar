## ADDED Requirements

### Requirement: Chasm Native Add-On Execution and Control-Plane Orchestration
The pure-Go `agent-sidecar` native add-on (`addons/ncm-chasm/`, binary `serviceradar-ncm-chasm`, `run_as: serviceradar`) SHALL embed `github.com/google/chasm/go` with zero Python dependencies for interactive SSH CLI automation.
Core and web-ng SHALL manage the add-on centrally via `Configure` RPC for scheduled backups, on-demand captures, diagnostics, parameterized Command Scripts, and rollbacks.
The add-on MUST keep collector credentials off disk and apply Chasm `secret: true` redaction to collector login credentials and `secret: true` runtime variables in execution traces and logs.

#### Scenario: Scheduled running-config capture via Chasm add-on
- **GIVEN** an active NCM profile targeting `in:devices vendor_name:Arista` with the built-in Arista EOS Chasm FSM and a matching SSH credential rule
- **WHEN** the scheduled capture window fires
- **THEN** the `ncm-chasm` add-on executes the Arista EOS Chasm FSM over SSH, disables paging, captures the verbatim running configuration, and relays bounded chunks (`<= 256 KiB` per frame) over `record-relay:v1` on `addons.records.ncm.v1`
- **AND** Core reassembles, SHA-256 verifies, and ingests the verbatim revision into `platform.network_config_revisions` without logging the SSH password or key

### Requirement: Chasm Capture and Command Transport
Core SHALL address `record-return:v1` requests of at most 64 KiB on `addons.returns.ncm.v1` with `Sr-Agent-Id` and `Sr-Addon-Instance` headers.
The add-on SHALL send all backup, diagnostic, script, and rollback outputs to Core in bounded `record-relay:v1` frames of at most 256 KiB on `addons.records.ncm.v1`, tagged with `return_id` when replying to an addressed request.

#### Scenario: On-demand capture dispatched from Device Details
- **GIVEN** an authorized operator triggering backup on device `sr:leaf-1` (`192.0.2.27`)
- **WHEN** Core publishes an addressed `<= 64 KiB` capture request with `Sr-Agent-Id` and `Sr-Addon-Instance` headers to `addons.returns.ncm.v1` (`record-return:v1`)
- **THEN** the assigned `ncm-chasm` add-on instance executes the capture and relays chunked frames (`<= 256 KiB` per frame, tagged with `return_id`) back to Core over `record-relay:v1` on `addons.records.ncm.v1`
- **AND** Core reassembles and SHA-256 verifies the payload and correlates completion back to the request by `return_id`

### Requirement: Parameterized Command Scripts and Diagnostics
Core SHALL compile operator-authored CLI Command Scripts (`mode: "C_SEQUENCE"`) and Diagnostics (`show ...` capture) with typed variable definitions (`name`, `type`, `default`, `required`, `secret`, `regex`) into vendor Chasm FSM definitions.
Core SHALL reject empty or invalid regular expressions and apply each optional `regex` to the string representation of the default and each resolved runtime value, including secret values.
Runtime values for `secret: true` variables MUST be validated, encrypted in flight with `AshCloak`, redacted in execution traces, and excluded from `AshPaperTrail` version snapshots.

#### Scenario: Command Script compiles to C_SEQUENCE Chasm FSM
- **GIVEN** a Command Script template `interface $iface\n description $desc` with required string variables `iface` and `desc` and a secret variable `bgp_key`
- **WHEN** Core compiles the script for Cisco IOS with `iface: "GigabitEthernet0/1"`, `desc: "Uplink"`, and `bgp_key: "synthetic-secret"`
- **THEN** the compiled Chasm FSM defines a configuration state with `mode: "C_SEQUENCE"`, renders the ordered commands, marks `bgp_key` as `secret: true` for trace redaction, and encrypts `bgp_key` in flight via `AshCloak`

### Requirement: DBOS-Style Durable Execution and Crash Recovery
`NcmExecution` SHALL use `AshStateMachine` and `AshPaperTrail.Resource` to manage fleet rollout lifecycles (`:pending -> :awaiting_approval -> :running -> :paused -> :completed | :failed | :cancelled`) with canary gating and bounded concurrency.
`NcmExecutionTarget` SHALL use `AshStateMachine` and `AshOban` to persist per-device step checkpoints (`:pending -> :pre_backup -> :executing -> :post_backup -> :verifying -> :completed`, plus `:rolling_back -> :rolled_back | :rollback_failed`, `:failed`) correlated by deterministic `return_id` so restarts resume without double-pushing config changes.

#### Scenario: Restart after dispatch resumes without double-pushing
- **GIVEN** an `NcmExecutionTarget` checkpointed in `:executing` with deterministic `return_id` after Core dispatched the `record-return:v1` command
- **WHEN** Core restarts and processes the delayed `record-relay:v1` completion carrying the same `return_id`
- **THEN** Core advances the target from `:executing` to `:post_backup` and does not dispatch a duplicate `C_SEQUENCE` push

### Requirement: Unified Credential Custody and Host Key Policy Enforcement
NCM captures, diagnostics, scripts, and rollbacks SHALL resolve device credentials exclusively from `platform.network_credential_secrets` via `platform.network_credential_rules` and SHALL enforce `ssh_host_key_policy` (`known_hosts`, `trust_on_first_use`, `skip_verify`).
Credentials MUST NOT be passed via environment variables, Helm values, or consumer-local secret columns.

#### Scenario: Host key mismatch rejected under known_hosts policy
- **GIVEN** a credential rule with `ssh_host_key_policy: :known_hosts` and a recorded host key for `192.0.2.27`
- **WHEN** the target presents a different SSH host key during execution
- **THEN** the `ncm-chasm` add-on aborts the session with `ssh_host_key_mismatch`, emits a redacted failure trace, and does not write a revision

### Requirement: Content-Addressed Verbatim Revisions and Chronological Captures
Core SHALL normalize volatile headers solely to compute `content_hash`, store 100% verbatim unaltered configuration text in `platform.network_config_revisions.body`, and key revisions by `(device_uid, config_kind, content_hash)`.
Core SHALL append `device_uid`, `config_kind`, `revision_id`, `previous_revision_id`, `captured_at`, `changed`, `lines_added`, and `lines_removed` to `platform.network_config_captures`.

#### Scenario: Rollback from B back to A preserves verbatim body and chronology
- **GIVEN** device `sr:leaf-1` captured with running config `A`, changed to `B`, and later rolled back to `A`
- **WHEN** the rollback capture of `A` is ingested
- **THEN** `platform.network_config_revisions` reuses verbatim revision `A` without altering its body or original `retrieved_at`
- **AND** `platform.network_config_captures` appends a new chronological entry with `revision_id: A`, `previous_revision_id: B`, `changed: true`, and accurate line counts

#### Scenario: Unchanged poll does not duplicate revisions
- **GIVEN** a router whose running config changed only in its `! Last configuration change at ...` timestamp header
- **WHEN** a subsequent capture is ingested
- **THEN** the normalized `content_hash` matches the latest capture's revision for `(device_uid, config_kind)`, `last_verified_at` is updated, and no duplicate revision or stanza rows are inserted

### Requirement: Hierarchical Stanza Decomposition
Core SHALL parse each new revision with `rust/network-config-downparser` (`network_config_v2`) across Cisco IOS/IOS-XE, NX-OS, IOS-XR, Arista EOS, Juniper Junos, VyOS, and MikroTik RouterOS into immutable `platform.network_config_stanzas` rows with `stanza_kind`, `stanza_key`, `parent_stanza_key`, `line_start`, `line_end`, `body_hash`, verbatim `body`, and JSONB `facts`, preserving `platform.network_config_interface_facts`.

#### Scenario: Multi-vendor config decomposed into typed verbatim stanzas
- **GIVEN** a captured running config containing `interface Ethernet1/1`, `router bgp 64496`, `ip access-list standard VTY-ACL`, and `ntp server 192.0.2.123`
- **WHEN** `network_config_v2` parses the revision
- **THEN** `platform.network_config_stanzas` contains distinct rows with `stanza_kind` values `interface`, `router_bgp`, `acl`, and `ntp`, accurate line ranges, `body_hash`, and unaltered stanza bodies

### Requirement: Stanza Drift Across Captures
Core SHALL compare the union of `(stanza_kind, parent_stanza_key, stanza_key)` identities across each capture's `previous_revision_id` and `revision_id`, returning `changed`, `previous_body_hash`, and `change_type` (`added`, `modified`, `removed`, `unchanged`).

#### Scenario: One nested stanza disappears
- **WHEN** a capture drops a stanza while retaining its namesake under another parent
- **THEN** the missing identity is marked `removed` and its previous hash remains available

### Requirement: RBAC-Gated Verbatim Configuration Access and Fleet Search
All NCM configuration reads, diffs, restores, diagnostics, script executions, and `pg_textsearch` BM25 fleet searches SHALL enforce explicit RBAC permissions (`ncm.configs.view`, `ncm.diagnostics.run`, `ncm.scripts.execute`, `ncm.configs.restore`) while preserving stored verbatim `body` columns and applying secret scrubbing exclusively to the searchable index projection (`body_searchable` / `body_tsv`) and execution traces.
Raw `body` MUST remain marked `sensitive? true` so `inspect/1` and AshAdmin redact it from logs and debug output.

#### Scenario: Unauthorized caller cannot read or search verbatim backups
- **GIVEN** a user or token lacking `ncm.configs.view`
- **WHEN** that caller requests a revision body, diff, or BM25 fleet config search
- **THEN** the system denies access with HTTP 403 / authorization error and returns no configuration text

### Requirement: Revision, Cross-Device, and Stanza Diff Engine
The system SHALL compute deterministic line-anchored side-by-side and unified diffs with inline word-level change highlights and copyable unified patch output between any two revisions of a device, between revisions of two different devices, or scoped to a specific `stanza_kind` / `stanza_key`.

#### Scenario: Side-by-side diff highlights modified lines and words
- **GIVEN** revision `#1` with `no ip http server` and `20 deny any log` and revision `#2` with `ip http server` and `20 permit any`
- **WHEN** an authorized operator requests `GET /api/v1/ncm/diff?from=<rev1>&to=<rev2>`
- **THEN** the API returns hunks with exact line numbers, added/removed counts (`+2 / -2`), inline word diff spans, and a valid unified patch string

### Requirement: Native Configuration Compliance Policy Packs
The system SHALL evaluate native declarative packs against verbatim CNPG revisions or stanzas using required/forbidden rules, `all`/`any`/`none` modes, and `whole_line`, literal substring, or regex matching.
Rules distinguishing enabled and negated directives MUST use `whole_line` matching anchored after trimming indentation.

#### Scenario: Management-plane hardening pack distinguishes negated HTTP server directive
- **GIVEN** the built-in management-plane hardening pack requiring `no ip http server` and forbidding `ip http server` using `whole_line` matching
- **WHEN** revision `#1` contains `no ip http server` and revision `#2` contains `ip http server`
- **THEN** revision `#1` is recorded `compliant` and revision `#2` is recorded `non_compliant` citing the failed rule and affected line range
