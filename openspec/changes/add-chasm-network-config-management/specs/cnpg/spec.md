## ADDED Requirements

### Requirement: Network Config Capture History, Stanza, Script, and Durable Execution Storage
CNPG SHALL replace revision uniqueness on `(device_uid, content_hash)` with `(device_uid, config_kind, content_hash)` and SHALL store verbatim configuration bodies in `platform.network_config_revisions.body` and `platform.network_config_stanzas.body`, while deriving a secret-scrubbed generated `body_searchable` column exclusively for search indexes and text filters.
Both `platform.network_config_captures` and `platform.network_config_stanzas` SHALL reference `platform.network_config_revisions(id)`, with `ON DELETE CASCADE` for stanzas.
CNPG SHALL also store `platform.network_config_profiles`, `platform.ncm_scripts`, `platform.ncm_diagnostics`, `platform.ncm_executions`, `platform.ncm_execution_versions`, `platform.ncm_execution_targets` (with unique `(execution_id, device_uid)` and unique `return_id`), `platform.network_config_compliance_packs`, and `platform.network_config_compliance_results`.

#### Scenario: Migration supports verbatim rollback history
- **WHEN** a device returns to a prior configuration containing AAA, SNMP, or local user secret lines
- **THEN** a new chronological capture references the original verbatim revision without duplicating or altering stored body bytes

### Requirement: Network Configuration Search Indexes
CNPG SHALL create BM25 indexes on secret-scrubbed `body_searchable` in `platform.network_config_revisions` and `platform.network_config_stanzas` when `pg_textsearch` is preloaded (`USING bm25 (body_searchable) WITH (text_config = 'simple')`) and skip them otherwise. Both tables MUST always retain GIN indexes for generated `tsvector('simple', ...)` over scrubbed text and `pg_trgm` on `body_searchable`.
Using the `'simple'` text configuration MUST preserve interface names, CIDRs, and network CLI keywords without English stop-word removal or stemming.

#### Scenario: CNPG cluster with pg_textsearch preloaded uses BM25 index
- **GIVEN** a CNPG cluster with `pg_textsearch` in `shared_preload_libraries`
- **WHEN** migrations and `core-elx` startup index reconciliation run
- **THEN** BM25 indexes are active on `platform.network_config_revisions(body_searchable)` and `platform.network_config_stanzas(body_searchable)`

#### Scenario: CNPG cluster without pg_textsearch falls back cleanly to tsvector GIN
- **GIVEN** a CNPG cluster where `pg_textsearch` is not preloaded
- **WHEN** migrations run and an authorized operator executes a fleet config search
- **THEN** migrations succeed without error and config search executes against the scrubbed `body_tsv` GIN and `pg_trgm` indexes without indexing embedded secrets
