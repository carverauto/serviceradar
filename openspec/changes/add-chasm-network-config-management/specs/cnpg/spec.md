## ADDED Requirements

### Requirement: Network Config Capture History, Stanza Storage, and BM25 Search Indexes
CNPG migrations SHALL replace the unique index on `platform.network_config_revisions(device_uid, content_hash)` with a unique index on `(device_uid, config_kind, content_hash)`, SHALL create `platform.network_config_captures` referencing `platform.network_config_revisions(id)` for chronological capture and rollback history, SHALL create `platform.network_config_stanzas` referencing `platform.network_config_revisions(id)` with `ON DELETE CASCADE`, and SHALL conditionally create `pg_textsearch` BM25 indexes (`USING bm25 (body_searchable) WITH (text_config = 'simple')`) when `pg_textsearch` is preloaded, while always maintaining generated `tsvector('simple', body_searchable)` GIN fallback indexes and `pg_trgm` GIN indexes on `network_config_revisions` and `network_config_stanzas`.
Using the `'simple'` text configuration MUST preserve interface names, CIDRs, and network CLI keywords without English stop-word removal or stemming.

#### Scenario: CNPG cluster with pg_textsearch preloaded uses BM25 index
- **GIVEN** a CNPG cluster with `pg_textsearch` in `shared_preload_libraries`
- **WHEN** migrations and `core-elx` startup index reconciliation run
- **THEN** BM25 indexes are active on `platform.network_config_revisions(body_searchable)` and `platform.network_config_stanzas(body_searchable)`

#### Scenario: CNPG cluster without pg_textsearch falls back cleanly to tsvector GIN
- **GIVEN** a CNPG cluster where `pg_textsearch` is not preloaded
- **WHEN** migrations run and an operator executes a fleet config search
- **THEN** migrations succeed without error and config search executes against the `tsvector('simple', body_searchable)` GIN and `pg_trgm` indexes
