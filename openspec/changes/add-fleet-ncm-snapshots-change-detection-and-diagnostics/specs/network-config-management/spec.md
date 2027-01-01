## ADDED Requirements

### Requirement: 100k-Device Fleet Snapshot Scheduling, Per-Agent Batching, and Unchanged Fast Path
The system MUST execute all multi-device NCM tasks (scheduled/on-demand snapshots, command scripts, diagnostics, syslog pushes, and bulk save-to-startup operations) across 100,000+ managed devices using cursor-paged, agent-sharded batched dispatch with Settings-configurable per-agent batch size, per-agent concurrency cap, optional fleet-wide concurrency ceiling, inter-batch delay, and mutating-task batch failure circuit breaker, and MUST use a content-addressed unchanged fast path for snapshots.
The scheduler MUST NOT materialize the full matched device cohort in memory at once, and MUST skip stanza re-parsing, stanza re-insertion, and unchanged compliance re-evaluation when a captured configuration's `sha256` hash matches the device's latest stored revision for that `config_kind`.

#### Scenario: Nightly 100k-device fleet snapshot executes in configurable per-agent batches without memory or DB write storms
- **WHEN** a nightly Snapshot Profile matching 100,000 devices across 40 edge agents starts with Settings configured to `batch_size_per_agent: 100` and `max_concurrent_tasks_per_agent: 50` over a 4-hour window
- **THEN** Core streams matching `device_uid`s in bounded keyset pages, dispatches at most 100 queued devices per active batch per agent with at most 50 concurrent sessions on each `serviceradar-ncm-chasm` sidecar, advances to the next batch as active batches drain, and for unchanged configs writes only a lightweight chronological capture verification row referencing the existing `revision_id` without re-parsing stanzas

#### Scenario: Mutating fleet command script or syslog push pauses on batch failure circuit breaker
- **WHEN** an operator launches a fleet Command Script or Syslog Push across 5,000 devices with `batch_size_per_agent: 100` and `batch_failure_abort_threshold_pct: 20` and 25 devices in an agent's first batch fail
- **THEN** Core halts dispatching subsequent batches for that fleet job, marks the job `paused_on_failure_threshold` with failure diagnostics, and awaits an explicit operator resume or abort action

#### Scenario: High-volume NCM snapshot and diagnostic history uses time partitioning
- **WHEN** snapshot runs, capture verification records, and diagnostic results accumulate over multiple months
- **THEN** CNPG stores them in time-partitioned tables with automated partition creation and O(1) partition-drop retention pruning

### Requirement: Single-Session Composite Device Snapshots and Startup-vs-Running Drift
The system MUST provide a first-class durable `NcmSnapshotRun` workflow (`AshStateMachine` + `AshOban`) that captures running configuration, startup configuration (when supported by the vendor), enabled canned diagnostics, and snapshot-attached user diagnostics inside a single pipelined SSH or gNMI session per device, and MUST compute normalized startup-vs-running drift.
Normalized comparison MUST ignore vendor-specific volatile header/timestamp comments via `rust/network-config-downparser` while preserving verbatim configuration bodies in CNPG.

#### Scenario: Dual-store vendor snapshot detects unsaved running configuration drift
- **WHEN** a snapshot runs on a Cisco IOS, Cisco NX-OS, or Arista EOS device whose running configuration differs from its startup configuration beyond volatile timestamp lines
- **THEN** the sidecar captures both `running` and `startup` configs in one session, Core marks `startup_running_in_sync = false`, records `unsaved_changes_detected_at`, exposes the startup-vs-running diff in API and UI, and emits an alert if drift persists past the configured grace threshold

#### Scenario: Partial diagnostic failure does not abort configuration capture
- **WHEN** one canned or user diagnostic command fails or is unsupported during a composite snapshot session
- **THEN** the sidecar records that diagnostic section's failure status and error detail while completing and relaying the remaining config captures and diagnostics from the same session

#### Scenario: Operator remediates unsaved startup-vs-running drift
- **WHEN** an operator with `ncm.scripts.execute` triggers "Save Running to Startup" on an out-of-sync device
- **THEN** Core dispatches the vendor-native save operation (`write memory` / `copy running-config startup-config` / gNMI save) and runs a follow-up verification snapshot confirming `startup_running_in_sync = true`

### Requirement: SRQL-Scoped Syslog Host Provisioning with Edge Polling-Agent Collector Mode
The system MUST allow operators to configure SRQL-scoped Syslog Target Policies in NCM Settings (UI and API) supporting `:polling_agent` (resolving to the IP of the edge agent polling the device), `:cluster_collector` (central ServiceRadar collector), and `:custom` targets, and MUST support dry-run preview, additive vendor provisioning, and syslog-target drift compliance checks.

#### Scenario: Polling-agent syslog mode resolves each device to its local edge collector IP
- **WHEN** a Syslog Target Policy with `target_mode: :polling_agent` matches devices across two edge sites served by agents at `192.0.2.10` and `198.51.100.20`
- **THEN** Core resolves each device's target syslog host to its assigned polling agent's advertised/routable collector IP (`192.0.2.10` or `198.51.100.20`), checks edge `log-collector` readiness on each agent, and renders the exact vendor CLI or OpenConfig gNMI preview before pushing

#### Scenario: Syslog push respects additive safety and optional startup save
- **WHEN** an operator executes a Syslog Target Policy push with default settings (`replace_existing_targets: false`, `save_config_after_push: true`)
- **THEN** the provisioning driver adds the resolved ServiceRadar syslog host without deleting unrelated existing syslog servers, saves running to startup if requested, and verifies the configured host on the subsequent snapshot

### Requirement: Syslog and Trap Config-Change Detection via Zen Rules with Configurable Coalesce Delay
The system MUST detect configuration-change syslog messages and SNMP config-change traps using ServiceRadar's existing Rust-NIF Zen Rules engine (`platform.zen_rules`, seeded via a managed `ncm-config-change-detection` rule pack and extensible by operators with custom regexes), publish matched signals asynchronously via JetStream (`ncm.change_detected.v1`), coalesce rapid change bursts per device over a Settings-configurable debounce window (default 10 minutes) bounded by a configurable max-wait ceiling (default 30 minutes), extract the change actor when present, and automatically trigger a composite Device Snapshot.

#### Scenario: Burst of Zen-matched config-change syslogs coalesces into one debounced snapshot
- **WHEN** a managed device emits 4 `%SYS-5-CONFIG_I` / `%SYS-5-CFG_CHG` syslog messages within 3 minutes from user `netops` at `203.0.113.15` and the configured debounce wait is 10 minutes
- **THEN** the managed Zen rule stamps `event_name: "ncm.config.change_detected"`, `attributes.ncm.change_detected: true`, and `attributes.ncm.actor: "netops"`, `rust/telemetry-writer` (`src/transforms/logs/`) publishes change signals via `outputs.state_inputs` onto JetStream `ncm.change_detected.v1` through an O(1) attribute check without blocking log writes, `Ncm.ChangeDetectionConsumer` correlates the device and coalesces all 4 signals into one `ncm_pending_change_triggers` row scheduled 10 minutes after the last event (capped at `first_event_at + max_wait`), and launches a single `NcmSnapshotRun` (`trigger_source: :syslog_change`) tagged with `actor: "netops"`

#### Scenario: Operator adds a custom vendor regex Zen rule for change detection
- **WHEN** an operator adds a custom `ZenRule` matching a vendor-specific configuration commit syslog regex that sets `attributes.ncm.change_detected = true`
- **THEN** normalized syslogs matching that custom Zen rule flow through the identical JetStream `ncm.change_detected.v1` debounce and snapshot pipeline without code changes or restarts

#### Scenario: ServiceRadar-initiated config pushes suppress redundant self-trigger loops
- **WHEN** ServiceRadar executes a managed config push or syslog-provisioning change that emits a config-change syslog message
- **THEN** the change-detection consumer recognizes the active self-trigger suppression window for that device and does not enqueue a redundant duplicate snapshot alongside the push's verification snapshot

### Requirement: Canned OCSF Diagnostics and BM25-Searchable User Diagnostics
The system MUST ship built-in Canned Diagnostics parsed deterministically in Rust (zero Python) and projected via JetStream into ServiceRadar's canonical OCSF, Inventory, Topology, L2, L3, and Hardware schemas, AND MUST persist User-Created Diagnostic outputs in CNPG with `pg_textsearch` BM25 full-text search (with automatic `tsvector` GIN fallback).

#### Scenario: Canned diagnostics populate canonical ports, topology, and inventory for CLI-only devices
- **WHEN** a snapshot executes canned diagnostics (`interfaces_and_ports`, `topology_neighbors`, `l2_mac_and_arp`, `routing_and_adjacencies`, `hardware_and_transceivers`, `vlans_and_stp`) on a device without SNMP enabled
- **THEN** `rust/network-config-downparser` extracts typed structured tables, Core publishes canonical observations via JetStream with `source: "ncm_diagnostic"`, and the device's Interfaces, LLDP/CDP Topology Links, L2 FDB/ARP, Routing Adjacencies, and Hardware Inventory appear in ServiceRadar's standard views respecting `SourceFactAuthority` precedence

#### Scenario: Operator runs fleet-wide BM25 full-text search across user-created diagnostic outputs
- **WHEN** a user-created diagnostic (for example `show bgp evpn summary` or a parameterized `show interface $iface transceiver`) runs across 10,000 devices during snapshots and an authorized operator queries `in:ncm_diagnostic_results` for a specific error string or prefix
- **THEN** CNPG serves ranked results using the `pg_textsearch` BM25 index (or `tsvector` GIN fallback) on `output_searchable`, enforcing `ncm.diagnostics.view` RBAC and preserving verbatim diagnostic blobs for snapshot-to-snapshot comparison

### Requirement: SRQL-Scoped Software Levels Compliance
The system MUST allow operators to define ordered, SRQL-scoped Software Level policies specifying expected OS or firmware versions for matching inventory cohorts (by vendor, model, OS version, site, or custom SRQL predicates) and MUST evaluate device compliance using vendor-aware version comparison against canonical `OcsfDevice` version facts.

#### Scenario: Operator defines a golden OS version rule for a hardware cohort and previews impact
- **WHEN** an operator creates a Software Level policy scoped to `in:devices vendor:cisco model:"C9300*"` requiring `target_version: "17.9.4a"` (`match_mode: :semver_min`) and requests a preview
- **THEN** Core evaluates matching devices using vendor-aware version comparison (e.g., classifying `17.10.1` and `17.9.4a` as `:compliant`, `17.3.5` as `:non_compliant`, and devices without a discovered version as `:unknown_version`), persists evaluations in `ncm_software_level_evaluations` via cursor-paged batches, and exposes non-compliant cohorts via `in:ncm_software_level_evaluations`, HTTP/JSON API, and the Software Levels UI

#### Scenario: Snapshot updates device OS version and automatically re-evaluates software level compliance
- **WHEN** a device upgraded to the target OS version completes a scheduled or syslog-triggered snapshot (including `hardware_and_transceivers` / `show version` discovery)
- **THEN** Core updates the device's canonical OS version fact and automatically re-evaluates its matched Software Level policy, transitioning its status from `:non_compliant` to `:compliant` and recording the evaluation timestamp

### Requirement: Fleet Snapshot, Syslog Policy, Software Level, and Diagnostic API, SRQL, and UI Parity
The system MUST expose all fleet snapshot, startup-vs-running drift, syslog target policy, change-detection settings, software-level compliance, and canned/user diagnostic capabilities API-first via authenticated RBAC-protected HTTP/JSON endpoints registered in `NarrowScopes`, corresponding SRQL entities, and modular Web-NG LiveView screens (`<= 500 LOC` per source file).

#### Scenario: Operator configures syslog policies, software levels, and change-detection wait time via API or Settings UI
- **WHEN** an operator with `ncm.manage` updates the change-detection debounce wait time, manages `ncm-config-change-detection` Zen rules, saves a Software Level policy, or creates an SRQL-scoped Syslog Target Policy via the HTTP/JSON API or NCM Settings LiveView
- **THEN** both surfaces invoke the same domain service, enforce identical RBAC and input validation, immediately sync updated Zen rules and debounce settings, and expose live snapshot, drift, software-level compliance, and diagnostic status through `in:ncm_snapshots`, `in:ncm_diagnostic_results`, `in:ncm_syslog_policies`, `in:ncm_change_triggers`, `in:ncm_software_level_policies`, and `in:ncm_software_level_evaluations`
