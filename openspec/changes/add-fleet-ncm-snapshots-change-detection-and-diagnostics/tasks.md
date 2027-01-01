## 1. Database Schema, Partitioning & Ash Resources
- [ ] 1.1 Create CNPG migration for `ncm_snapshot_runs` (time-partitioned), `ncm_syslog_policies`, `ncm_pending_change_triggers`, `ncm_canned_diagnostics`, `ncm_diagnostic_results` (time-partitioned, with `pg_textsearch` BM25 + `tsvector` GIN fallback + `pg_trgm` indexes), `ncm_software_level_policies`, `ncm_software_level_evaluations`, and device NCM summary drift columns (`startup_running_in_sync`, `unsaved_changes_detected_at`, `last_snapshot_at`).
- [ ] 1.2 Add Ash resources (`AshStateMachine` + `AshOban` on `NcmSnapshotRun`, `Ash.Policy.Authorizer` RBAC on all resources) and idempotent seeders for the managed `ncm-config-change-detection` Zen rule pack (`ZenRuleSeeder`) and the 6 canned diagnostics.
- [ ] 1.3 Add monthly partition maintenance worker and configurable retention pruning for `network_config_captures`, `ncm_snapshot_runs`, and `ncm_diagnostic_results`.

## 2. 100k-Scale Fleet Batching, Concurrency & Unchanged Fast Path
- [ ] 2.1 Implement NCM Fleet Execution Settings (`batch_size_per_agent`, `max_concurrent_tasks_per_agent`, `max_concurrent_tasks_fleet`, `inter_batch_delay_seconds`, `batch_failure_abort_threshold_pct`) with global defaults, per-agent overrides, and per-task overrides, synced into `serviceradar-ncm-chasm` `Configure` RPC.
- [ ] 2.2 Implement cursor-paged, `(partition_id, agent_id)`-sharded batched fleet dispatcher (`FleetSnapshotScheduler` + shared multi-device batch runner for snapshots, command scripts, diagnostics, syslog pushes, and bulk save-to-startup) with windowed jitter, `Oban.insert_all` chunking, and mutating-batch failure circuit breaker.
- [ ] 2.3 Implement content-addressed unchanged fast path in `Ncm.Ingest` (skip downparser stanza re-extraction, stanza writes, and unchanged compliance re-runs when `sha256` matches latest revision).
- [ ] 2.4 Add scale benchmark and load-simulation tests validating 100,000-device keyset batched fan-out bounded memory, per-agent batch limits, circuit-breaker pause behavior, and unchanged-snapshot write amplification.

## 3. Startup-vs-Running Drift & Single-Session Sidecar Pipelining
- [ ] 3.1 Add `canonical_hash(vendor, body)` in `rust/network-config-downparser` (ignoring volatile timestamp/header comments across IOS/NX-OS/EOS/Junos/SR Linux/RouterOS) and expose via `network_config_nif`.
- [ ] 3.2 Implement `snapshot` single-session pipelining in `go/cmd/serviceradar-ncm-chasm` (capturing `running`, `startup`, canned diagnostics, and user diagnostics in one SSH/gNMI session with per-section status and bounded memory/WAL journaling).
- [ ] 3.3 Compute `startup_running_in_sync` and `unsaved_changes_detected_at` in `Ncm.Ingest`, emit drift alerts past the configurable grace window, and wire the RBAC-guarded "Save Running to Startup" remediation action.

## 4. SRQL-Scoped Syslog Host Provisioning
- [ ] 4.1 Implement `Ncm.SyslogPolicyResolver` resolving `:polling_agent` (using agent `advertised_syslog_ip` / routable IP + edge `log-collector` health check), `:cluster_collector`, and `:custom` SRQL-scoped policies.
- [ ] 4.2 Implement vendor syslog-provisioning command/gNMI generators (Cisco IOS/NX-OS, Arista EOS, Juniper Junos, Nokia SR Linux, MikroTik RouterOS) with dry-run preview, additive-by-default rules, optional `save_config_after_push`, and syslog-target compliance checks.

## 5. Syslog & Trap Config-Change Detection via Zen Rules
- [ ] 5.1 Author and seed the managed `ncm-config-change-detection` Zen rule pack (`priv/zen/rules/ncm_config_change_*.json` + `ZenRuleSeeder`) covering Cisco IOS/IOS-XE, Cisco NX-OS, Arista EOS, Juniper Junos, Nokia SR Linux, MikroTik RouterOS, and SNMP config-change traps (`ciscoConfigManEvent`), stamping `event_name: "ncm.config.change_detected"` and `attributes.ncm.*` (including extracted `actor` and `actor_source_ip`).
- [ ] 5.2 Add non-blocking O(1) `attributes.ncm.change_detected` tap in `rust/telemetry-writer/src/transforms/logs/` (`json_zen.rs` + `rules_promo.rs`) publishing matched signals via `outputs.state_inputs` onto JetStream `ncm.change_detected.v1` (with Core resolving `source_ip`/`hostname` to `device_uid` when not already stamped).
- [ ] 5.3 Implement `Ncm.ChangeDetectionConsumer` and `ncm_pending_change_triggers` coalescing (`debounce_seconds` default 600s, `max_wait_seconds` default 1800s, self-trigger suppression, and global rate cap) with end-to-end Zen -> JetStream -> debounce -> snapshot tests.

## 6. Canned OCSF Diagnostics & BM25 User Diagnostics
- [ ] 6.1 Implement modular Rust CLI/gNMI diagnostic parsers in `rust/network-config-downparser/src/diagnostics/` (each `<= 500 LOC`) for `interfaces_and_ports`, `topology_neighbors`, `l2_mac_and_arp`, `routing_and_adjacencies`, `hardware_and_transceivers`, and `vlans_and_stp` with Hegel fuzz tests.
- [ ] 6.2 Implement `Ncm.CannedDiagnosticProjector` publishing structured observations via JetStream into ServiceRadar's canonical OCSF/Inventory/Topology/L2/L3/Hardware ingestors with `source: "ncm_diagnostic"` and `SourceFactAuthority` precedence.
- [ ] 6.3 Implement `Ncm.DiagnosticStore` persisting user-created diagnostic outputs in `ncm_diagnostic_results` with BM25/trigram fleet search, optional `store_only_on_change` dedup, and snapshot-to-snapshot diagnostic diffing.

## 7. SRQL-Scoped Software Levels Compliance
- [ ] 7.1 Implement deterministic vendor-aware network OS version comparator (Cisco IOS/IOS-XE/NX-OS, Arista EOS, Juniper Junos, Nokia SR Linux, MikroTik RouterOS) supporting `:exact`, `:allowlist`, `:semver_min`, `:semver_range`, and bounded `:regex`.
- [ ] 7.2 Implement `Ncm.SoftwareLevelEvaluator` with single-device post-snapshot evaluation, cursor-paged 100k-scale fleet re-evaluation (`AshOban`), dry-run preview stats, and OCSF compliance-transition events.

## 8. API-First Surface, SRQL, NarrowScopes & Web-NG UI
- [ ] 8.1 Add Rust SRQL query modules (`ncm_snapshots.rs`, `ncm_diagnostic_results.rs`, `ncm_syslog_policies.rs`, `ncm_change_triggers.rs`, `ncm_software_levels.rs`) and register in SRQL catalog.
- [ ] 8.2 Add authenticated RBAC-protected HTTP/JSON API controllers (snapshots, startup-vs-running drift, save-to-startup, syslog policies & dry-run/push, change-detection debounce settings & Zen pack link, canned/user diagnostics & BM25 search, software-level policies/preview/evaluations) and register in `NarrowScopes` with positive/negative scope tests.
- [ ] 8.3 Build modular Web-NG LiveView surfaces (each `<= 500 LOC`): NCM Settings (Syslog Target Policies + Edge Agent Collector Readiness + Change Detection Wait/Zen Rule Pack Management + Fleet Batching/Concurrency), Snapshots & Unsaved Drift Queue, Software Levels Compliance (policy builder with live preview + fleet rollup + non-compliant queue), Canned/User Diagnostics Library & BM25 Fleet Search, and Device Details Snapshot/Startup-vs-Running Diff/Diagnostics/Software Level tabs.
- [ ] 8.4 Verify all new/changed source files are `<= 500 LOC` and pass full Go (`-race`), Rust, SRQL, Core, Web-NG, and contract Bazel RBE suites.
