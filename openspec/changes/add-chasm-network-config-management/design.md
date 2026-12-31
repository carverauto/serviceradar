## Context
ServiceRadar already has an initial NCM foundation built for external config ingest:
- `platform.network_config_revisions` (`ServiceRadar.NetworkConfig.Revision`, content-addressed on `(device_uid, content_hash)`, `body` marked `sensitive? true`, operator-only read).
- `platform.network_config_interface_facts` populated by `rust/network-config-downparser` (`network_config_v1`).
- `pg_textsearch` (BM25) baked into `serviceradar-cnpg:18.4.0-sr5` with a proven conditional migration + `tsvector` GIN fallback pattern in `20261220090000_create_docs_search_tables.exs`.
- Unified SSH credentials (`:ssh_private_key`, `:username_password`) and `ssh_host_key_policy` in `network_credential_secrets` / `network_credential_rules`.
- Native Go `agent-sidecar` add-on framework (`addons/sample-addon/`) supporting `Configure`, `record-relay:v1`, and `record-return:v1` over `go-plugin` AutoMTLS without granting add-ons direct DB or NATS credentials.

## Goals / Non-Goals
- Goals:
  - Replace external RANCID / Oxidized / OpenText NA dependencies with a clean, first-party NCM stack managed centrally from `web-ng` / `core`.
  - Use `github.com/google/chasm/go` inside a pushed-artifact Go native add-on so FSM engine and vendor driver updates ship independently of `serviceradar-agent`.
  - Store both full content-addressed revisions AND typed hierarchical stanzas in CNPG so operators can search, diff, and run compliance checks at both full-config and stanza granularity.
  - Prevent credential leakage: never index raw secret material (SNMP communities, TACACS/RADIUS keys, password hashes) into `pg_textsearch` or search snippets.
- Non-Goals:
  - Automated configuration push/remediation (write-mode config changes) in Phase 1; this proposal covers read-only capture, diff, search, and compliance auditing. Write-mode automation with change-approval workflows is deferred to a follow-up spec.
  - Supporting unencrypted Telnet by default; Telnet MUST be opt-in per credential rule with explicit policy acknowledgement.

## Decisions
- Decision: Deliver the Chasm NCM runner as a Go `agent-sidecar` native add-on (`addons/ncm-chasm/`, `run_as: serviceradar`) using `record-relay:v1` (scheduled/event-driven captures) and `record-return:v1` (on-demand capture dispatches from `web-ng` / `core`).
  - Alternatives considered: Embedding Chasm directly inside `serviceradar-agent` (tightly couples NCM vendor FSM/library churn to base agent releases and bloats the core agent binary); standalone Kubernetes-only daemon (breaks edge reachability behind NAT/firewalls).
- Decision: Store large configs via chunked `record-relay:v1` envelopes (<= 256 KiB per frame, reassembled and SHA-256 verified by Core) or agent-gateway object upload for configs exceeding 1 MiB, keeping the add-on's transport contract identical to existing native add-ons.
- Decision: Use `text_config = 'simple'` (not `'english'`) for `pg_textsearch` BM25 and `tsvector` fallback indexes on `body_searchable`, paired with `pg_trgm` GIN indexes.
  - Rationale: Network configs contain interface names (`Ethernet1/24`, `xe-0/0/41`), CIDRs (`192.0.2.0/24`), ACL names (`VTY-ACL`), and IOS directives (`no ip http server`) that English stemming mangles or drops as stop words (`no`, `in`, `out`, `up`).
- Decision: Compute a deterministic secret-scrubbed `body_searchable` text column inside the Rust downparser before writing to CNPG, replacing recognized secret values (`enable secret`, `password 7`, `snmp-server community`, `key 7`, `authentication-key`, `pre-shared-key`) with `[REDACTED]`.
  - Rationale: Lets operators search config directives across thousands of devices via BM25/trigram without exposing secrets in search indexes or result excerpts; raw `body` remains operator-only and `sensitive? true`.
- Decision: Decompose configs into `platform.network_config_stanzas` with `stanza_kind`, `stanza_key`, `parent_stanza_key`, `body_hash`, `line_start`, `line_end`, and structured `facts` JSONB.
  - Rationale: Enables instant stanza-level diffing ("which `router_bgp` or `acl` stanzas changed this week?"), fleet drift comparison, and stanza-scoped compliance checks without re-parsing entire configs at query time.

## Risks / Trade-offs
- Config size growth over years of polling -> Content-addressed deduplication on `(device_uid, config_kind, content_hash)` only stores a new revision and its stanzas when config bytes actually change; unchanged polls only bump `last_verified_at`.
- Vendor CLI quirks (paging, timestamps, volatile NTP/crypto noise) -> Chasm vendor FSMs disable paging (`terminal length 0` / `| no-more`), and the Rust normalizer strips configurable volatile header comments (`! Last configuration change at ...`, `! NVRAM config last updated ...`) before hashing so spurious timestamps do not create false diffs.
- `pg_textsearch` not preloaded on older CNPG clusters -> Follow `platform.doc_chunks`'s conditional extension/index creation pattern with automatic `tsvector` GIN fallback and startup BM25 index reconciliation in `core-elx`.

## Migration Plan
1. Add `platform.network_config_stanzas`, revision diff/search columns, compliance tables, and conditional `pg_textsearch` BM25 + `tsvector` + `pg_trgm` indexes via Ash/Ecto migrations.
2. Upgrade `rust/network-config-downparser` to `network_config_v2` (multi-vendor stanza parser, normalizer, secret scrubber, diff NIF) with background backfill for existing `v1` revisions.
3. Ship `addons/ncm-chasm/` Go native add-on + control-plane NCM profile/schedule orchestrator + credential grant redemption.
4. Expose HTTP/JSON APIs, SRQL entities, built-in compliance policy packs, and LiveView Config Backups / Diff / Search / Compliance UI.
