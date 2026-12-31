## 1. CNPG Schema, Captures, Stanzas & Search Indexes
- [ ] 1.1 Replace `network_config_revisions_device_hash_uidx` with a unique index on `(device_uid, config_kind, content_hash)`, extend `platform.network_config_revisions` with `last_verified_at`, `stanza_count`, `vendor_syntax`, and secret-scrubbed `body_searchable`, update `ServiceRadar.NetworkConfig.Revision` Ash identity (`[:device_uid, :config_kind, :content_hash]`, without overwriting `retrieved_at` on upsert) and `latest_for_device(device_uid, config_kind)`, update `ServiceRadar.NetworkConfig.Ingest.submit/2` to scope comparisons by `(device_uid, config_kind)`, and create `platform.network_config_captures` (`ServiceRadar.NetworkConfig.Capture`) recording `device_uid`, `config_kind`, `source`, `revision_id`, `previous_revision_id`, `captured_at`, `changed`, `lines_added`, and `lines_removed` so `A -> B -> A` rollbacks preserve chronology without duplicating bodies.
- [ ] 1.2 Create `platform.network_config_stanzas` migration and `ServiceRadar.NetworkConfig.Stanza` Ash resource (`revision_id`, `device_uid`, `stanza_kind`, `stanza_key`, `parent_stanza_key`, `ordinal`, `line_start`, `line_end`, `body_hash`, `body`, `body_searchable`, `facts` JSONB), immutable per content-addressed revision.
- [ ] 1.3 Add conditional `pg_textsearch` BM25 (`text_config = 'simple'`) indexes with generated `tsvector('simple', ...)` GIN fallback and `pg_trgm` GIN indexes on `network_config_revisions` and `network_config_stanzas`, plus startup BM25 index ensure hook.
- [ ] 1.4 Create `platform.network_config_profiles`, `platform.network_config_compliance_packs`, and `platform.network_config_compliance_results` migrations and Ash resources.

## 2. Rust Downparser v2, Normalizer, Secret Scrubber & Diff NIF
- [ ] 2.1 Extend `rust/network-config-downparser` to `network_config_v2` supporting IOS/IOS-XE/NX-OS/Arista EOS indentation trees, Juniper Junos brace/set syntax, and Nokia SR Linux hierarchical configs.
- [ ] 2.2 Implement volatile-line normalization (for content hashing) and secret scrubbing (for `body_searchable`) with comprehensive unit and property tests using synthetic fixtures only.
- [ ] 2.3 Implement Myers/patience line diff + inline word-level diff + stanza-keyed diff NIF functions exposed to `ServiceRadar.NetworkConfig.Diff`.

## 3. Google Chasm Native Add-On & Control-Plane Orchestration
- [ ] 3.1 Add `github.com/google/chasm/go` dependency to `go.mod` / Bazel and scaffold `addons/ncm-chasm/` (`addon.yaml`, `config.schema.json`, `serviceradar-ncm-chasm` Go binary) advertising `record-relay:v1` and `record-return:v1`.
- [ ] 3.2 Implement SSH transport adapter (honoring `ssh_host_key_policy`), native Go Chasm FSM executor with secret redaction and bounded execution timeouts (zero Python), and bounded chunked `record-relay:v1` / `record-return:v1` config relay.
- [ ] 3.3 Ship built-in declarative Chasm FSM definitions for Cisco IOS/IOS-XE, Cisco NX-OS, Arista EOS, Juniper Junos, Nokia SR Linux, and MikroTik RouterOS.
- [ ] 3.4 Implement Core NCM scheduler, SRQL target compiler (`network_config_profiles`), short-lived credential grant broker (using `network_credential_secrets` / `network_credential_rules`), `addons.records.ncm.v1` ingestor, and on-demand `addons.returns.ncm.v1` dispatch.

## 4. Compliance Policy Packs Engine
- [ ] 4.1 Implement native compliance evaluator supporting full-config and stanza-scoped rules (`all` / `any` / `none` required/forbidden `whole_line` directive, literal substring, or regex patterns, severity, remediation guidance).
- [ ] 4.2 Seed baseline hardening policy packs (Cisco IOS/NX-OS, Arista EOS, Juniper Junos management-plane AAA, NTP, secrets, syslog, SNMP using `whole_line` directive matching for negated vs positive directives such as `no ip http server` vs `ip http server`) and unify interface-stanza compliance with `interface-config-compliance`.

## 5. HTTP API, SRQL & LiveView UI
- [ ] 5.1 Expose RBAC-protected HTTP/JSON APIs for NCM profiles, on-demand capture, chronological capture/revision history, revision/cross-device/stanza diffs, BM25/trigram config search, and compliance results (with `NarrowScopes` registration).
- [ ] 5.2 Add SRQL entities `in:network_config_revisions`, `in:network_config_stanzas` (evaluating `changed` and `previous_body_hash` by comparing each `network_config_captures` revision stanza `body_hash` against `previous_revision_id`), and `in:network_config_compliance` in `rust/srql` and register them in `srql/catalog.ex`.
- [ ] 5.3 Build LiveView UI surfaces: Fleet Config Backups (Devices, Problems, Recent Changes, Config Search, Compare, Compliance Packs) and Device Details Config tab (revision switcher, side-by-side/unified diff with inline word highlights and patch copy, stanza explorer, on-demand Backup Now button).
- [ ] 5.4 Run end-to-end tests against synthetic SSH/Chasm mock targets and live containerlab switches (Arista cEOS / Nokia SR Linux).
