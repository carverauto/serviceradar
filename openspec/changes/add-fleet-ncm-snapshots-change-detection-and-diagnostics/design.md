# Design: 100k-Scale Fleet NCM Snapshots, Syslog Change Detection, and OCSF/BM25 Diagnostics

## Context

Proposals 2 (`add-chasm-network-config-management`) and 6 (`add-gnmi-yang-network-config-management`) deliver single-device SSH/gNMI config capture, content-addressed revisions, hierarchical stanzas, diffing, compliance rules, and parameterized scripts/diagnostics. To replace OpenText Network Automation (HPNA) in large ISP, enterprise, and AI-fabric environments (100,000+ managed network elements), ServiceRadar needs five tightly coupled operational capabilities:

1. Fleet-scale nightly snapshot scheduling that distributes 100k+ devices across edge agents without OOMing Core, saturating CNPG, or tripping AAA/TACACS+ rate limits.
2. Composite **Device Snapshots** capturing running + startup configs (with normalized startup-vs-running drift detection) plus canned and custom diagnostics in a single device session.
3. SRQL-scoped **Syslog Host Provisioning** that can target a central cluster `log-collector`, custom syslog servers, or the **same edge polling agent IP** hosting `serviceradar-ncm-chasm` + co-located `log-collector`.
4. **Syslog-Driven Config Change Detection** that detects vendor config-change syslog events (and optional SNMP config-change traps), coalesces edits over a configurable wait window (default 10 minutes), extracts the change actor, and automatically snapshots the device.
5. **Dual Diagnostic Pipelines**: built-in Canned Diagnostics parsed in Rust and projected via JetStream into ServiceRadar's canonical OCSF/Inventory/Topology/L2/L3/Hardware schemas, alongside User-Created Diagnostics persisted verbatim in CNPG with `pg_textsearch` BM25 full-text search.
6. **SRQL-Scoped Software Levels Compliance**: OpenText NA-style golden OS/firmware version policies scoped by SRQL queries (vendor, model, OS version, site, group) evaluated against canonical device version facts across 100k+ devices.

All production source files added by this change MUST remain modular (`<= ~500 LOC` per file), zero-Python, API-first (HTTP/JSON + shared domain service + SRQL + `NarrowScopes`), JetStream-first for telemetry/observations, and backed exclusively by unified CNPG credentials (`network_credential_secrets` / `network_credential_rules`).

## Goals / Non-Goals

- **Goals**:
  - Sustain 100,000+ devices in nightly snapshot windows (e.g., 4 hours across 25–50 edge agents = ~14–28 devices/min/agent) with <5% DB write amplification when configs are unchanged.
  - Execute running config, startup config, canned diagnostics, and snapshot-attached user diagnostics inside ONE pipelined SSH/gNMI session per device snapshot.
  - Detect startup-vs-running drift accurately without false positives from volatile device timestamp/header comments.
  - Let operators configure syslog target rules via SRQL (including `:polling_agent` mode), preview and push syslog configuration onto devices, and tune change-detection debounce timers in NCM Settings UI & API.
  - Project canned diagnostic facts into canonical ServiceRadar inventory/topology/L2/L3/hardware read models via JetStream so CLI-only or SNMP-restricted devices get full Observium/ServiceRadar visibility.
  - Provide sub-second BM25 full-text search over user-created diagnostic outputs across the fleet.
- **Non-Goals**:
  - Adding Python, TextFSM, NTC-Templates-Python, or Perl/Expect drivers anywhere in the stack.
  - Allowing collectors or `serviceradar-ncm-chasm` to write directly to CNPG or StarRocks (all relay/observation flows go through JetStream and Core projectors).
  - Running 100,000 concurrent SSH sessions from a single agent process; 100k+ scale is achieved by horizontal agent distribution + per-agent session caps + windowed pacing.

## Decisions

### Decision 1: 100k+ Scale Fan-Out via Keyset-Paged Per-Agent Batching, Concurrency Caps & Unchanged Fast Path
- **Choice**: `FleetSnapshotScheduler` (and the shared fleet task dispatcher used by Command Scripts, Diagnostics, Syslog Pushes, and bulk Save-to-Startup tasks) streams devices matching a task's SRQL query in keyset-ordered batches (ordered by `device_uid`), shards them by `(partition_id, agent_id)`, and dispatches **bounded per-agent batches** instead of flooding all 100k targets at once:
  - **`batch_size_per_agent`** (default `100`, configurable in NCM Settings UI globally, per-agent, and per-job): maximum number of devices queued in an active batch wave for a single edge agent before waiting for that batch to drain (plus optional `inter_batch_delay_seconds`).
  - **`max_concurrent_tasks_per_agent`** (default `50`, configurable e.g. `1..250`, mapping directly to OpenText NA's "100 concurrent tasks per Horizontal Core" model — except horizontally distributed across ServiceRadar's edge agents!): pushed to `serviceradar-ncm-chasm`'s `max_concurrent_sessions` via `Configure` RPC AND enforced at Core dispatch.
  - **`max_concurrent_tasks_fleet`** (optional global ceiling across all agents, preventing central CNPG/NATS/TACACS+ saturation when hundreds of edge agents run simultaneously).
  - **`batch_failure_abort_threshold_pct`** (optional circuit breaker for mutating tasks such as Command Scripts / Syslog Pushes, e.g., pause remaining batches if >20% of a completed batch fails, surfaced in UI with Resume/Abort controls).
  - **Windowed Nightly Jitter**: Scheduled nightly fleet snapshots also support `window_seconds` (e.g., 14,400s for a 4-hour window) to pace batch dispatches smoothly across the maintenance window via chunked `Oban.insert_all/2`.
- **Scaling Math**: With 20 edge agents × `max_concurrent_tasks_per_agent = 50` (1,000 concurrent device sessions) and ~6s per pipelined snapshot, 100,000 devices complete in ~10 minutes; with 4 edge agents × `100` concurrent tasks (directly analogous to 4 OpenText NA Horizontal Cores × 100 tasks = 400 concurrent sessions), 100,000 devices complete in ~25 minutes — well inside any nightly window.
- **Unchanged Content-Addressed Fast Path**:
  - When a captured `running` or `startup` config arrives at `Ncm.Ingest`, Core hashes the verbatim body (`sha256`). If the hash equals the device's current latest revision for that `config_kind`, Core skips `network-config-downparser` stanza extraction, skips rewriting `network_config_stanzas` and BM25 index terms, and skips re-evaluating unchanged compliance packs; it records only the lightweight chronological `network_config_captures` verification row (`changed: false`, referencing the existing `revision_id`).
  - Monthly PostgreSQL range partitions on `network_config_captures`, `ncm_snapshot_runs`, and `ncm_diagnostic_results` keep active indexes small and make retention drops O(1) (`DROP TABLE` partition instead of `DELETE` vacuum storms).
- **Sidecar Journal Scaling**: `serviceradar-ncm-chasm` stores completed multi-MB result payloads in per-`return_id` sidecar files (or compact NDJSON WAL + periodic compaction) instead of rewriting a monolithic JSON journal file on every admission/completion, eliminating lock starvation at high snapshot throughput.
- **Alternatives Considered**: Loading all matching devices into one Elixir list and spawning tasks (OOMs at 100k devices and stampedes agents/AAA).

### Decision 2: Single-Session Composite Snapshot Execution
- **Choice**: Introduce a `snapshot` operation mode in `serviceradar-ncm-chasm` (both Chasm SSH and gNMI transports). Core sends ONE addressed `record-return:v1` Snapshot manifest containing:
  - `capture_kinds`: e.g. `["running", "startup"]` (filtered by vendor capability)
  - `canned_diagnostics`: list of enabled canned diagnostic IDs (e.g. `["interfaces_and_ports", "topology_neighbors", "hardware_and_transceivers"]`)
  - `user_diagnostics`: list of attached custom diagnostic commands + typed variable values
- The sidecar opens ONE SSH session (or ONE gNMI channel), executes `disable_paging` once, runs each section in sequence under bounded per-step timeouts and total byte budgets, and streams back typed section payloads over `record-relay:v1` (each section tagged with `section_kind`, `section_key`, `status`, `sha256`). Partial section failure (e.g., an unsupported `show lldp` on an old switch) marks that section `failed` without aborting config capture!
- **Why**: At 100k devices/night, running 6 separate SSH logins per device produces 600,000 SSH handshakes and 600,000 TACACS+ auth requests. Pipelining inside one session cuts AAA load and handshake latency by 6x while guaranteeing configs and diagnostics represent a coherent point-in-time snapshot.

### Decision 3: Normalized Startup-vs-Running Drift Comparison
- **Choice**: Expose `canonical_hash(vendor, body)` from `rust/network-config-downparser` that strips vendor-specific volatile header/comment lines (e.g., Cisco `! Last configuration change at ...`, `! NVRAM config last updated at ...`, `Current configuration : 12345 bytes`, Arista `! Time: ...`) before hashing, while preserving the 100% verbatim body in `network_config_revisions`.
- On every snapshot where both `running` and `startup` are captured:
  - `startup_running_in_sync = (running.canonical_hash == startup.canonical_hash)`.
  - If out of sync, Core updates `unsaved_changes_detected_at` (preserving the earliest timestamp while drift persists) on the device's NCM summary, computes a cached startup-vs-running diff on demand, and emits an OCSF/alert notification if drift persists beyond the Settings-configured `unsaved_drift_alert_after_minutes` (default 1440m / 24h; set `0` for immediate alert).
  - Provide an RBAC-guarded (`ncm.scripts.execute`) action to run vendor-native config save (`write memory` / `copy running-config startup-config` / gNMI save RPC) followed by an automatic verification snapshot.

### Decision 4: SRQL-Scoped Syslog Target Policies (`polling_agent` | `cluster_collector` | `custom`)
- **Choice**: Store ordered rules in `platform.ncm_syslog_policies` (`name`, `priority`, `enabled`, `srql_query`, `target_mode`, `custom_targets` JSONB, `port`, `transport`, `facility`, `source_interface`, `vrf`, `save_config_after_push`, `auto_remediate_drift`).
- Resolution order for a device: highest-priority matching enabled policy (first match wins, with optional multi-target fan-out when `custom_targets` lists primary + secondary collectors).
- When `target_mode == :polling_agent`:
  1. Resolve the polling agent assigned to the device (from NCM profile / agent assignment / partition default).
  2. Resolve the collector address from `agent.advertised_syslog_ip` (explicit operator override on the edge agent if NATted or multi-homed) falling back to `agent.management_ip` / observed routable IP.
  3. Surface a live readiness badge in UI & pre-flight API check verifying whether `log-collector` (edge syslog receiver) is registered/healthy on that agent — warning the operator before pushing if no edge syslog listener is active on that agent!
- When `target_mode == :cluster_collector`: resolve from global NCM/Platform setting `central_syslog_collector_host` + `port` + `transport`.
- **Vendor Syslog Push Drivers**: Deterministic Chasm CLI command templates (plus OpenConfig `/system/logging/remote-servers` for gNMI targets) with mandatory **Dry-Run Preview** before fleet push. Never removes unrelated pre-existing syslog servers unless the operator explicitly enables `replace_existing_targets` (default `false` — additive & safe!).

### Decision 5: Non-Blocking Syslog & Trap Config-Change Detection via Zen Rules & Coalesced Debounce Timer
- **Choice**:
  - **Reuse Zen (`platform.zen_rules` + `rust/zen-normalize` Rustler NIF)** — do NOT build a second regex engine or parallel pattern table in Elixir. Ship a managed Zen rule pack (`pack_id: "ncm-config-change-detection"`, seeded via `ZenRuleSeeder` from `priv/zen/rules/`) covering Cisco IOS/IOS-XE, Cisco NX-OS, Arista EOS, Juniper Junos, Nokia SR Linux, MikroTik RouterOS, and SNMP config-change traps (`ciscoConfigManEvent`), using GoRules JDM `contains(...)` pre-filters + `extract(body, regex)[1]` capture expressions (matching existing `coraza_waf.json` / `syslog_severity.json` patterns).
  - Operators can enable, disable, edit, or add arbitrary vendor/custom regex Zen rules in the existing Zen Rules UI (linked directly from NCM Settings -> Change Detection!).
  - Matching Zen rules stamp canonical fields onto the normalized log record:
    - `event_name = "ncm.config.change_detected"`
    - `attributes.ncm.change_detected = true`
    - `attributes.ncm.vendor`, `attributes.ncm.change_kind` (`"running_modified"` | `"startup_saved"` | `"commit_completed"`), `attributes.ncm.actor`, `attributes.ncm.actor_source_ip`, `attributes.ncm.rule_name`.
  - In `rust/telemetry-writer/src/transforms/logs/` (`json_zen.rs` and `rules_promo.rs`), perform an O(1) attribute check (`attributes.ncm.change_detected == true`) on already-Zen-normalized log records and emit a compact `outputs.state_inputs` JSON signal onto JetStream subject **`ncm.change_detected.v1`** (`device_uid` when present or `source_ip`/`hostname` for Core device correlation, `rule_name`, `vendor`, `change_kind`, `observed_at`, `actor`, `actor_source_ip`, `syslog_excerpt`, `syslog_event_id`) -- never adding new consumers or processors to legacy Elixir `EventWriter`. Log ingestion never waits on NCM DB writes and gains full OCSF/SRQL visibility into `event_name:ncm.config.change_detected` logs automatically.
  - `Ncm.ChangeDetectionConsumer` consumes `ncm.change_detected.v1`, resolves the device's applicable change-detection policy (`debounce_seconds` default `600`, `max_wait_seconds` default `1800`, `enabled` default `true`), and atomically upserts `platform.ncm_pending_change_triggers`:
    - `scheduled_for = LEAST(now() + debounce_seconds, first_event_at + max_wait_seconds)`
    - Increments `event_count`, preserves `first_event_at`, updates `last_event_at`, `last_actor`, `last_syslog_excerpt`.
  - A periodic lightweight sweeper / scheduled Oban worker claims due rows (`WHERE scheduled_for <= now() AND state = 'pending' FOR UPDATE SKIP LOCKED`), transitions them to `dispatched`, and launches a single composite `NcmSnapshotRun` (`trigger_source: :syslog_change` or `:snmp_trap_change`, carrying `triggered_by_actor` and `trigger_event_count` onto the capture audit record!).
  - **Self-Trigger Suppression**: When ServiceRadar itself pushes a config or syslog update, it records a short-lived suppression window (or correlates the resulting snapshot) so ServiceRadar's own post-push verification snapshot does not trigger a redundant second change-detection loop!
- **Alternatives Considered**: Building a dedicated `ncm_change_detection_patterns` table and Elixir regex matcher (rejected — duplicates ServiceRadar's existing Rust-NIF Zen rule engine, Rule Editor UI, and pack management).

### Decision 6: Dual Diagnostic Pipelines (Canned OCSF Projections vs User BM25 Blobs)
- **Canned Diagnostics (Structured, JetStream -> Canonical OCSF/Inventory/Topology)**:
  - Shipped as immutable versioned definitions in `platform.ncm_canned_diagnostics` (seeded & enableable per Snapshot Profile):
    1. `interfaces_and_ports` -> `discovered_interfaces` / OCSF interface inventory
    2. `topology_neighbors` (LLDP/CDP) -> JetStream topology observation -> `MapperResultsIngestor` / `TopologyLink` / Dgraph
    3. `l2_mac_and_arp` (FDB + ARP) -> JetStream L2 observation -> `L2InventorySnapshot` ingestor
    4. `routing_and_adjacencies` (BGP/OSPF/IS-IS/route summary) -> JetStream routing observation -> `RoutingSnapshotIngestor`
    5. `hardware_and_transceivers` (version, chassis/modules/serials, DOM) -> `OcsfDevice` source facts + JetStream hardware/DOM pipeline
    6. `vlans_and_stp` (VLANs + STP port roles/states) -> JetStream L2 observation -> `L2InventorySnapshot`
  - **Zero Python**: All CLI table parsers live in `rust/network-config-downparser/src/diagnostics/` (modular per domain, `<= 500 LOC` each, exposed via Rustler NIF, covered by Hegel fuzz tests). For gNMI devices, OpenConfig JSON payloads map directly to the same typed intermediate structs.
  - **Source-Authority Precedence**: Published with `source: "ncm_diagnostic"`. Live SNMP/gNMI telemetry remains authoritative for high-frequency counters and real-time oper status, while `ncm_diagnostic` populates CLI-only devices and corroborates inventory/topology/routing records.
  - Raw canned output MAY optionally be retained (`retain_raw_output: boolean`, default `true` with shorter TTL, e.g. 30 days) for operator troubleshooting while structured projections live in canonical tables.
- **User-Created Diagnostics (BM25 Searchable Blobs in CNPG)**:
  - Stored in partitioned `platform.ncm_diagnostic_results` (`id`, `snapshot_run_id`, `device_uid`, `diagnostic_id`, `diagnostic_name`, `captured_at`, `transport`, `status`, `duration_ms`, `content_hash`, `output_verbatim`, `output_searchable`, `output_bytes`, `variables_redacted`, `changed`).
  - Indexed with `pg_textsearch` BM25 (`USING bm25 (output_searchable) WITH (text_config = 'simple')`, automatic `tsvector` GIN fallback if `pg_textsearch` is unavailable) + `pg_trgm` GIN index, gated behind `ncm.diagnostics.view` RBAC.
  - Optional deduplication (`store_only_on_change` per diagnostic) stores unchanged runs by `content_hash` reference while still exposing latest output per device for BM25 fleet search!

### Decision 7: SRQL-Scoped Software Levels Compliance & Vendor-Aware Version Comparison
- **Choice**: Add `platform.ncm_software_level_policies` (`name`, `description`, `priority`, `enabled`, `srql_query`, `match_mode` in `[:exact, :allowlist, :semver_min, :semver_range, :regex]`, `target_version`, `allowed_versions` JSONB, `min_version`, `max_version`, `version_regex`, `target_image_filename`, `target_image_sha256`, `severity`, `advisory_url`) and `platform.ncm_software_level_evaluations` (`device_uid`, `policy_id`, `observed_version`, `observed_model`, `observed_vendor`, `expected_version`, `status` in `[:compliant, :non_compliant, :unknown_version]`, `evaluated_at`, `delta_summary`).
- **Source Agnostic**: Evaluates against canonical `OcsfDevice` vendor/model/OS-version facts regardless of whether they came from SNMP, gNMI, IPAM sync, or NCM `hardware_and_transceivers` (`show version`) canned diagnostics.
- **Vendor-Aware Version Comparator**: Network OS version strings are not strict SemVer (e.g., Cisco IOS-XE `17.9.4a`, Cisco IOS `15.2(7)E8`, NX-OS `10.4(4)`, Arista EOS `4.31.2F`, Juniper Junos `23.4R2-S1`, Nokia SR Linux `24.7.1`, RouterOS `7.16.1`). Provide a deterministic tokenized comparator (numeric segments compared numerically, train/maintenance suffixes compared cleanly) alongside `:exact`, `:allowlist`, and bounded `:regex`.
- **100k-Scale Evaluation & Live Preview**:
  - Single-device evaluation runs automatically at the end of every `NcmSnapshotRun` and on device OS-version fact updates.
  - Fleet-wide re-evaluation runs via cursor-paged `AshOban` batches (500 devices/page) whenever a policy is saved or on a scheduled sweep, upserting `ncm_software_level_evaluations` on `(device_uid, policy_id)` and emitting OCSF compliance transition events when a device flips into `:non_compliant`.
  - Provide a dry-run preview endpoint (`POST /api/v2/ncm/software-levels/preview`) returning matched device count + compliant/non-compliant/unknown breakdown before saving a policy.

## Risks / Trade-offs

- **Risk**: 100k nightly snapshots generating 100k × 5 canned diagnostic projections simultaneously could spike JetStream or CNPG write IOPS.
  - **Mitigation**: Windowed deterministic jitter across the nightly window (e.g., 4h -> ~7 devices/sec fleet-wide), per-agent concurrency caps, unchanged content-hash fast path for configs, and batched JetStream ingestion with backpressure.
- **Risk**: Syslog change-detection storms during bulk automation (e.g., Ansible pushing to 5,000 devices at once).
  - **Mitigation**: Per-device coalescing (`ncm_pending_change_triggers`), JetStream buffering on `ncm.change_detected.v1`, per-agent concurrency limiter, and optional global change-triggered snapshot rate cap (`max_change_snapshots_per_minute`, overflow smoothly queued rather than dropped).
- **Risk**: Pushing syslog config via CLI could lock out or disrupt logging on an edge router if syntax varies by OS minor version.
  - **Mitigation**: Mandatory Dry-Run preview, additive-by-default rules (`replace_existing_targets: false`), Chasm vendor `R_FAILURE` error-pattern abort, and explicit `save_config_after_push` opt-in.
- **Risk**: Edge `:polling_agent` mode selected when `log-collector` is not deployed on that edge agent.
  - **Mitigation**: Pre-flight readiness check in API & Settings UI warns clearly per matched agent and refuses blind fleet push unless overridden or edge `log-collector` is healthy.

## Migration Plan

1. Additive CNPG migrations only (`ncm_snapshot_runs`, `ncm_syslog_policies`, `ncm_pending_change_triggers`, `ncm_canned_diagnostics`, `ncm_diagnostic_results`, `ncm_software_level_policies`, `ncm_software_level_evaluations`, plus device NCM summary columns `startup_running_in_sync` and `unsaved_changes_detected_at`). Zero destructive edits to existing tables.
2. Seed the managed `ncm-config-change-detection` Zen rule pack via `ZenRuleSeeder` and the canned diagnostic catalog idempotently via migration/seeder.
3. Roll out `serviceradar-ncm-chasm` single-session snapshot protocol with backward compatibility (`record-return:v1` keeps single-command `backup`/`diagnostic`/`script`/`restore` working alongside new `snapshot` op).
4. Enable change-detection trigger consumer behind a Settings toggle (default enabled for matched devices with NCM profiles, 10-minute debounce wait).

## Open Questions

1. **Startup-vs-Running Alert Grace Default**: Should unsaved running-config drift alert immediately on detection, or default to a 24-hour grace period (configurable in Settings UI) so daytime maintenance windows don't page operators before they finish saving? (Proposed default: 24 hours, configurable down to 0.)
2. **Syslog Target Push Default (`save_config_after_push`)**: Should the "Configure Syslog" action default to saving running → startup (`wr mem`) after pushing syslog hosts, or leave it unchecked by default so operators opt in per push (matching OpenText NA's checkbox)? (Proposed default: opt-in checkbox per push / policy flag.)
3. **User Diagnostic Secret Redaction**: Mirroring verbatim config backups, should user diagnostic blobs store verbatim output protected strictly by `ncm.diagnostics.view` RBAC while only scrubbing known secret patterns from the `output_searchable` BM25 index column? (Proposed: yes — verbatim output under RBAC, scrubbed `output_searchable` for BM25 index.)
