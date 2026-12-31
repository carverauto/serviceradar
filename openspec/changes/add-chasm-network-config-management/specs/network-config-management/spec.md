## ADDED Requirements

### Requirement: Chasm Native Add-On Execution and Control-Plane Orchestration
The native Go `agent-sidecar` add-on (`addons/ncm-chasm/`, `serviceradar-ncm-chasm`) SHALL embed `github.com/google/chasm/go` for interactive SSH capture. Core and web-ng SHALL support SRQL-targeted profiles via `Configure` RPC and scheduled or on-demand single-device backups.
The add-on MUST run non-root without bundling or requiring Python, keep credentials off disk and redact them from Chasm histories and logs.

#### Scenario: Scheduled running-config capture via Chasm add-on
- **GIVEN** an active NCM profile targeting `in:devices vendor_name:Arista` with the built-in Arista EOS Chasm FSM and a matching SSH credential rule
- **WHEN** the scheduled capture window fires
- **THEN** the `ncm-chasm` add-on redeems the short-lived credential grant, runs the Arista EOS Chasm FSM over SSH, disables paging, captures running configuration, and relays bounded chunks (`<= 256 KiB` per frame) over `record-relay:v1` on `addons.records.ncm.v1`
- **AND** Core reassembles, SHA-256 verifies, and ingests the revision into `platform.network_config_revisions` without logging the SSH password or key

### Requirement: Chasm Capture Transport
Core SHALL address `record-return:v1` requests of at most 64 KiB with `Sr-Agent-Id` and `Sr-Addon-Instance` headers. The add-on SHALL send both scheduled and on-demand configurations to Core in `record-relay:v1` frames of at most 256 KiB.

#### Scenario: On-demand capture dispatched from Device Details
- **GIVEN** an authenticated operator clicking "Backup Now" on device `sr:leaf-1` (`192.0.2.27`)
- **WHEN** Core publishes an addressed `<= 64 KiB` capture request with `Sr-Agent-Id` and `Sr-Addon-Instance` headers to `addons.returns.ncm.v1` (`record-return:v1`)
- **THEN** the assigned `ncm-chasm` add-on instance executes the capture and relays the captured config chunks (`<= 256 KiB` per frame, tagged with the request's `return_id`) back to Core over `record-relay:v1` on `addons.records.ncm.v1` within the configured timeout
- **AND** Core reassembles and SHA-256 verifies the payload and correlates completion back to the on-demand request by `return_id`

### Requirement: Unified Credential Custody and Host Key Policy Enforcement
NCM captures SHALL resolve device SSH credentials exclusively from `platform.network_credential_secrets` via `platform.network_credential_rules` and SHALL enforce the rule's `ssh_host_key_policy` (`known_hosts`, `trust_on_first_use`, `skip_verify`).
Credentials MUST NOT be passed via environment variables, Helm values, or plaintext config columns.

#### Scenario: Host key mismatch rejected under known_hosts policy
- **GIVEN** a credential rule with `ssh_host_key_policy: :known_hosts` and a recorded host key for `192.0.2.27`
- **WHEN** the target presents a different SSH host key during capture
- **THEN** the `ncm-chasm` add-on aborts the session with `ssh_host_key_mismatch`, records a failed capture audit event, and does not write a revision

### Requirement: Content-Addressed Revisions and Chronological Captures
Core SHALL deterministically normalize volatile headers and key `platform.network_config_revisions` by `(device_uid, config_kind, content_hash)`. Ash identities, latest lookups and ingest hash comparisons MUST respect `(device_uid, config_kind)`.
Core SHALL append `device_uid`, `config_kind`, `revision_id`, `previous_revision_id`, `captured_at`, `changed`, `lines_added` and `lines_removed` to `platform.network_config_captures`.

#### Scenario: Identical running and startup configs coexist without collision
- **GIVEN** device `sr:leaf-1` whose `running` and `startup` configurations normalize to the same `content_hash`
- **WHEN** both `running` and `startup` captures are ingested
- **THEN** `platform.network_config_revisions` stores distinct rows for `(:running, content_hash)` and `(:startup, content_hash)` without collision
- **AND** latest-revision lookups for `:running` and `:startup` resolve independently

#### Scenario: Rollback from B back to A preserves chronology without duplicating bodies
- **GIVEN** device `sr:leaf-1` captured with running config `A`, then changed to `B`, and later rolled back to `A`
- **WHEN** the rollback capture of `A` is ingested
- **THEN** `platform.network_config_revisions` reuses revision `A` without duplicating its body or stanzas and without overwriting its original `retrieved_at`
- **AND** `platform.network_config_captures` appends a new chronological entry with `revision_id: A`, `previous_revision_id: B`, `changed: true`, and accurate `lines_added`/`lines_removed`

#### Scenario: Unchanged poll does not duplicate revisions
- **GIVEN** a router whose running config changed only in its `! Last configuration change at ...` timestamp header
- **WHEN** a subsequent capture is ingested
- **THEN** the normalized `content_hash` matches the latest capture's revision for `(device_uid, config_kind)`, `last_verified_at` is updated, and no duplicate revision or stanza rows are inserted

### Requirement: Hierarchical Stanza Decomposition
Core SHALL parse each new revision with `rust/network-config-downparser` (`network_config_v2`) into typed `platform.network_config_stanzas` rows with `stanza_kind`, `stanza_key`, `parent_stanza_key`, `line_start`, `line_end`, `body_hash`, `body`, secret-scrubbed `body_searchable` and JSONB `facts`, preserving `platform.network_config_interface_facts`.

#### Scenario: Multi-stanza config decomposed into typed rows
- **GIVEN** a captured Cisco/Arista running config containing `interface Ethernet1/1`, `router bgp 65536`, `ip access-list standard VTY-ACL`, and `ntp server 192.0.2.123`
- **WHEN** `network_config_v2` parses the revision
- **THEN** `platform.network_config_stanzas` contains distinct rows with `stanza_kind` values `interface`, `router_bgp`, `acl`, and `ntp` along with accurate line ranges and `body_hash` values

### Requirement: Stanza Drift Across Captures
Core SHALL compare the union of `(stanza_kind, parent_stanza_key, stanza_key)` identities across each capture's `previous_revision_id` and `revision_id`, returning `changed`, `previous_body_hash` and `change_type` (`added`, `modified`, `removed`, `unchanged`).

#### Scenario: One nested stanza disappears
- **WHEN** a capture drops a stanza but retains its namesake under another parent
- **THEN** the missing identity is marked `removed` and its previous hash remains available

### Requirement: Secret-Scrubbed Fleet Configuration Search
The system SHALL scrub recognized secret values (SNMP community strings, `enable secret`, `password 7`, TACACS/RADIUS/BGP keys, pre-shared keys) into `body_searchable` before indexing, and SHALL provide fast ranked full-text and substring search across revisions and stanzas via authenticated API and UI.
Raw `body` MUST remain marked `sensitive? true` and restricted to operator-or-higher RBAC roles.

#### Scenario: Operator searches fleet configs without exposing secrets
- **GIVEN** a revision containing `enable secret 9 $9$synthetic_hash` and `no ip http server`
- **WHEN** an operator searches for `ip http server`
- **THEN** the matching revision and stanza are returned ranked by relevance
- **AND** `body_searchable` and search snippets replace the secret hash with `[REDACTED]`

### Requirement: Revision, Cross-Device, and Stanza Diff Engine
The system SHALL compute deterministic side-by-side and unified diffs with inline word-level change highlights and copyable unified patch output between any two revisions of a device, between revisions of two different devices, or scoped to a specific `stanza_kind` / `stanza_key`.

#### Scenario: Side-by-side diff highlights modified lines and words
- **GIVEN** revision `#1` with `no ip http server` and `20 deny any log` and revision `#2` with `ip http server` and `20 permit any`
- **WHEN** an operator requests `GET /api/v1/network-configs/diff?from=<rev1>&to=<rev2>`
- **THEN** the API returns hunks with exact line numbers, added/removed counts (`+2 / -2`), inline word diff spans, and a valid unified patch string

### Requirement: Native Configuration Compliance Policy Packs
The system SHALL evaluate native declarative packs against full CNPG revisions or stanzas using required/forbidden rules, all/any modes and whole-line, literal substring or regex matches. It SHALL emit per-device verdicts, failing rules and compliance drift events.
Rules distinguishing enabled and negated directives MUST use `whole_line` matching anchored after trimming indentation.

#### Scenario: Management-plane hardening pack passes compliant negated HTTP server directive
- **GIVEN** the built-in management-plane hardening pack using `whole_line` directive matching to require `no ip http server` and forbid `ip http server`
- **WHEN** revision `#1` containing `no ip http server` (and no `ip http server` line) is ingested for `sr:core-sw-01`
- **THEN** the compliance evaluator records a `compliant` verdict without falsely triggering the forbidden `ip http server` rule

#### Scenario: Management-plane hardening pack flags insecure HTTP server
- **GIVEN** the built-in management-plane hardening pack using `whole_line` directive matching to require `no ip http server` and forbid `ip http server`
- **WHEN** revision `#2` containing the directive line `ip http server` is ingested for `sr:core-sw-01`
- **THEN** the compliance evaluator records a `non_compliant` verdict citing the failed rule and affected line range, and surfaces the violation in the Compliance UI and API
