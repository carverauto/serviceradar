# Change: Add Native Network Configuration Management (NCM) Powered by Google Chasm

## Why
Network operators replacing Observium or legacy NCM suites (RANCID, Oxidized, OpenText Network Automation) need automated device configuration backups, revision history, side-by-side diffs, cross-fleet configuration search, and compliance policy checks without maintaining brittle Perl/Expect scripts or external NCM appliances. ServiceRadar already persists `platform.network_config_revisions` and `platform.network_config_interface_facts`, ships a Rust config downparser (`rust/network-config-downparser`), bundles `pg_textsearch` (BM25) and `pg_trgm` in CNPG, and manages SSH credentials in `platform.network_credential_secrets`. Embedding `github.com/google/chasm/go` inside a control-plane-managed native add-on lets ServiceRadar collect configs declaratively across vendors and decompose them into searchable, diffable, compliance-ready stanzas in CNPG.

## What Changes
- Add a Go `agent-sidecar` native add-on (`addons/ncm-chasm/`, binary `serviceradar-ncm-chasm`) embedding `github.com/google/chasm/go` (Apache-2.0) as the declarative FSM execution engine for SSH device config capture, managed centrally from `web-ng` / `core` via SRQL-targeted NCM backup profiles, `Configure` RPC, addressed Core-to-add-on `record-return:v1` on-demand capture requests (<= 64 KiB), and add-on-to-Core chunked `record-relay:v1` config delivery (<= 256 KiB per frame).
- Ship built-in declarative Chasm FSM vendor profiles matching `network_config_v2` supported syntaxes (Cisco IOS/IOS-XE, Cisco NX-OS, Arista EOS, Juniper Junos, Nokia SR Linux) using unified `network_credential_secrets` / `network_credential_rules` (`ssh_host_key_policy`) and Chasm secret redaction in execution traces.
- Separate content-addressed revision storage (`platform.network_config_revisions` keyed by `(device_uid, config_kind, content_hash)`) from chronological capture/change history (`platform.network_config_captures` recording `revision_id`, `previous_revision_id`, `captured_at`, `changed`, `lines_added`, `lines_removed`) so rollbacks (`A -> B -> A`) preserve exact chronology without duplicating bodies.
- Extend `rust/network-config-downparser` (`network_config_v2`) to decompose configs across IOS/EOS/NX-OS/Junos/SR-Linux syntaxes into content-addressed hierarchical typed stanzas persisted in `platform.network_config_stanzas` (`stanza_kind`, `stanza_key`, `parent_stanza_key`, `line_start`, `line_end`, `body_hash`, `body`, `body_searchable`, `facts` JSONB) while continuing to populate `network_config_interface_facts`.
- Add secret-scrubbed `pg_textsearch` BM25 indexes (`text_config = 'simple'`, with automatic `tsvector` GIN fallback matching `platform.doc_chunks`) plus `pg_trgm` GIN indexes on `network_config_revisions` and `network_config_stanzas` for fast fleet-wide config search.
- Add a Rust/Elixir diff engine (side-by-side, unified, inline word highlights, patch copy, cross-device compare, and stanza-level drift diffing) and native declarative Compliance Policy Packs (Cisco IOS/NX-OS, Arista EOS, Juniper Junos hardening rules for AAA, NTP, secrets, syslog, SNMP, plus interface stanza checks).
- Expose authenticated, RBAC-protected HTTP/JSON APIs, SRQL entities (`in:network_config_revisions`, `in:network_config_stanzas`, `in:network_config_compliance`), and LiveView UI tabs (Config Backups, Recent Changes, Config Search, Compare/Diff, Compliance, and Device Details Config tab).

## Impact
- Affected specs: `network-config-management` (new), `cnpg`, `srql`
- Affected code:
  - `addons/ncm-chasm/` and `go/cmd/addons/ncm-chasm/` (new Go native add-on using `github.com/google/chasm/go`)
  - `rust/network-config-downparser/` (v2 multi-vendor stanza parser + secret scrubber + diff NIF)
  - `elixir/serviceradar_core/lib/serviceradar/network_config/` (stanzas, profiles, Chasm orchestration, BM25 search, diff, compliance packs)
  - `elixir/serviceradar_core/priv/repo/migrations/` (`network_config_captures`, `network_config_stanzas`, `(device_uid, config_kind, content_hash)` unique index, revision search columns, BM25/GIN/trgm indexes, compliance tables)
  - `rust/srql/src/query/` (`network_config_revisions.rs`, `network_config_stanzas.rs`, `network_config_compliance.rs`)
  - `elixir/web-ng/lib/serviceradar_web_ng_web/controllers/api/` and `live/config_backups_live/` + `live/device_live/`
