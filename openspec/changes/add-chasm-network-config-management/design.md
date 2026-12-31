## Context
ServiceRadar already has an initial NCM foundation built for external config ingest:
- `platform.network_config_revisions` (`ServiceRadar.NetworkConfig.Revision`, currently content-addressed on `(device_uid, content_hash)` without `config_kind`, `body` marked `sensitive? true`, operator-only read).
- `platform.network_config_interface_facts` populated by `rust/network-config-downparser` (`network_config_v1`).
- `pg_textsearch` (BM25) baked into `serviceradar-cnpg:18.4.0-sr5` with a proven conditional migration + `tsvector` GIN fallback pattern in `20261220090000_create_docs_search_tables.exs`.
- Unified SSH credentials (`:ssh_private_key`, `:username_password`) and `ssh_host_key_policy` in `network_credential_secrets` / `network_credential_rules`.
- Native Go `agent-sidecar` add-on framework (`addons/sample-addon/`) supporting `Configure`, `record-relay:v1`, and `record-return:v1` over `go-plugin` AutoMTLS without granting add-ons direct DB or NATS credentials.

## Goals / Non-Goals
- Goals:
  - Replace external RANCID / Oxidized / OpenText NA dependencies with a clean, first-party NCM stack managed centrally from `web-ng` / `core`.
  - Use `github.com/google/chasm/go` inside a pushed-artifact Go native add-on so FSM engine and vendor driver updates ship independently of `serviceradar-agent`, with zero Python runtime or `chasm-engine` PyPI dependencies.
  - Store content-addressed revisions (`platform.network_config_revisions`), chronological capture/change transitions (`platform.network_config_captures`), and typed hierarchical stanzas (`platform.network_config_stanzas`) in CNPG so operators can track rollback chronology, search, diff, and run compliance checks at both full-config and stanza granularity.
  - Prevent credential leakage: never index raw secret material (SNMP communities, TACACS/RADIUS keys, password hashes) into `pg_textsearch` or search snippets.
- Non-Goals:
  - Automated configuration push/remediation (write-mode config changes) in Phase 1; this proposal covers read-only SSH capture, diff, search, and compliance auditing. Write-mode automation with change-approval workflows is deferred to a follow-up spec.
  - Python-based Chasm execution (`chasm-engine` PyPI package); zero Python is permitted -- only native Go (`github.com/google/chasm/go`) or Rust implementations may execute Chasm FSMs.

## Decisions
- Decision: Deliver the Chasm NCM runner as a Go `agent-sidecar` native add-on (`addons/ncm-chasm/`, `run_as: serviceradar`) using SSH transport, `record-relay:v1` (scheduled/event-driven captures), and `record-return:v1` (on-demand capture dispatches from `web-ng` / `core`). Zero Python (no `chasm-engine` PyPI dependency) is permitted; only native Go (`github.com/google/chasm/go`) or Rust implementations may execute Chasm FSMs.
  - Alternatives considered: Embedding Chasm directly inside `serviceradar-agent` (tightly couples NCM vendor FSM/library churn to base agent releases and bloats the core agent binary); running Python `chasm-engine` (rejected: introduces an unwanted Python runtime and supply-chain surface); standalone Kubernetes-only daemon (breaks edge reachability behind NAT/firewalls).
- Decision: Transport large configs solely via bounded chunked `record-relay:v1` and `record-return:v1` envelopes (<= 256 KiB per frame, reassembled and SHA-256 verified by Core), keeping the add-on's transport contract identical to existing native add-ons.
- Decision: Separate content-addressed revision storage (`platform.network_config_revisions`, keyed by `(device_uid, config_kind, content_hash)`) from chronological capture and change history (`platform.network_config_captures` recording `device_uid`, `config_kind`, `revision_id`, `previous_revision_id`, `captured_at`, `changed`, `lines_added`, `lines_removed`). Replace the existing `(device_uid, content_hash)` unique index (`network_config_revisions_device_hash_uidx`), Ash identity `:device_content_hash`, `Revision.latest_for_device/2`, and `Ingest.submit/2` comparisons so all deduplication and lookups are scoped by `(device_uid, config_kind)`.
  - Rationale: Prevents identical `running` and `startup` configs from colliding, stops upserts from overwriting `retrieved_at`, and preserves exact rollback chronology (`A -> B -> A` records a new capture transitioning `previous_revision_id: B` -> `revision_id: A` with `changed: true`) without duplicating stored revision or stanza bodies.
- Decision: Use `text_config = 'simple'` (not `'english'`) for `pg_textsearch` BM25 and `tsvector` fallback indexes on `body_searchable`, paired with `pg_trgm` GIN indexes.
  - Rationale: Network configs contain interface names (`Ethernet1/24`, `xe-0/0/41`), CIDRs (`192.0.2.0/24`), ACL names (`VTY-ACL`), and IOS directives (`no ip http server`) that English stemming mangles or drops as stop words (`no`, `in`, `out`, `up`).
- Decision: Compute a deterministic secret-scrubbed `body_searchable` text column inside the Rust downparser before writing to CNPG, replacing recognized secret values (`enable secret`, `password 7`, `snmp-server community`, `key 7`, `authentication-key`, `pre-shared-key`) with `[REDACTED]`.
  - Rationale: Lets operators search config directives across thousands of devices via BM25/trigram without exposing secrets in search indexes or result excerpts; raw `body` remains operator-only and `sensitive? true`.
- Decision: Decompose each content-addressed revision into immutable rows in `platform.network_config_stanzas` with `stanza_kind`, `stanza_key`, `parent_stanza_key`, `body_hash`, `line_start`, `line_end`, and structured `facts` JSONB. Derive stanza-level `changed` and `previous_body_hash` per chronological capture in `platform.network_config_captures` by comparing the stanza `body_hash` of `capture.revision_id` against the matching `(stanza_kind, stanza_key)` `body_hash` in `capture.previous_revision_id`.
  - Rationale: Keeps `platform.network_config_stanzas` strictly content-addressed (so `A -> B -> A` rollbacks never mutate stored stanza rows) while enabling exact stanza-level drift queries ("which `router_bgp` or `acl` stanzas changed this week?" via `changed:true`) that exclude unchanged stanzas from revisions where only another stanza changed.

## Risks / Trade-offs
- Config size growth over years of polling -> Content-addressed deduplication in `platform.network_config_revisions` on `(device_uid, config_kind, content_hash)` stores unique revision and stanza bodies once, while `platform.network_config_captures` records chronological transitions (`changed: true`, `previous_revision_id`, `lines_added`, `lines_removed`) and unchanged polls bump `last_verified_at` without duplicating bodies or mutating `retrieved_at`.
- Vendor CLI quirks (paging, timestamps, volatile NTP/crypto noise) -> Chasm vendor FSMs disable paging (`terminal length 0` / `| no-more`), and the Rust normalizer strips configurable volatile header comments (`! Last configuration change at ...`, `! NVRAM config last updated ...`) before hashing so spurious timestamps do not create false diffs.
- `pg_textsearch` not preloaded on older CNPG clusters -> Follow `platform.doc_chunks`'s conditional extension/index creation pattern with automatic `tsvector` GIN fallback and startup BM25 index reconciliation in `core-elx`.

## Migration Plan
1. Replace `network_config_revisions_device_hash_uidx` with a unique index on `(device_uid, config_kind, content_hash)`, update `Revision` Ash identity/lookups and `Ingest.submit/2` to scope by `config_kind`, and add `platform.network_config_captures`, `platform.network_config_stanzas`, revision search columns, compliance tables, and conditional `pg_textsearch` BM25 + `tsvector` + `pg_trgm` indexes via Ash/Ecto migrations.
2. Upgrade `rust/network-config-downparser` to `network_config_v2` (multi-vendor stanza parser, normalizer, secret scrubber, diff NIF) with background backfill for existing `v1` revisions.
3. Ship `addons/ncm-chasm/` Go native add-on + control-plane NCM profile/schedule orchestrator + credential grant redemption.
4. Expose HTTP/JSON APIs, SRQL entities, built-in compliance policy packs, and LiveView Config Backups / Diff / Search / Compliance UI.
