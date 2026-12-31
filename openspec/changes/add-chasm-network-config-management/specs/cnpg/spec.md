## ADDED Requirements

### Requirement: Network Config Capture History and Stanza Storage
CNPG SHALL replace revision uniqueness on `(device_uid, content_hash)` with `(device_uid, config_kind, content_hash)`. Both `platform.network_config_captures` and `platform.network_config_stanzas` SHALL reference `platform.network_config_revisions(id)`, with `ON DELETE CASCADE` for stanzas.

#### Scenario: Migration supports rollback history
- **WHEN** a device returns to a prior configuration
- **THEN** a new chronological capture can reference the original revision

### Requirement: Network Configuration Search Indexes
CNPG SHALL create BM25 indexes on revisions and stanzas when pg_textsearch is preloaded (`USING bm25 (body_searchable) WITH (text_config = 'simple')`) and skip them otherwise. Both tables MUST always retain GIN indexes for generated `tsvector('simple', body_searchable)` and `pg_trgm`.
Using the `'simple'` text configuration MUST preserve interface names, CIDRs, and network CLI keywords without English stop-word removal or stemming.

#### Scenario: CNPG cluster with pg_textsearch preloaded uses BM25 index
- **GIVEN** a CNPG cluster with `pg_textsearch` in `shared_preload_libraries`
- **WHEN** migrations and `core-elx` startup index reconciliation run
- **THEN** BM25 indexes are active on `platform.network_config_revisions(body_searchable)` and `platform.network_config_stanzas(body_searchable)`

#### Scenario: CNPG cluster without pg_textsearch falls back cleanly to tsvector GIN
- **GIVEN** a CNPG cluster where `pg_textsearch` is not preloaded
- **WHEN** migrations run and an operator executes a fleet config search
- **THEN** migrations succeed without error and config search executes against the `tsvector('simple', body_searchable)` GIN and `pg_trgm` indexes
