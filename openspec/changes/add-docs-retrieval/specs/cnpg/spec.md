## ADDED Requirements

### Requirement: CNPG image ships pg_textsearch for BM25
The CNPG image SHALL build `pg_textsearch` from a pinned release and verify it with the extension ABI check. The migration SHALL attempt to create the extension and its BM25 indexes only when available and preloaded. Missing support or insufficient privileges SHALL NOT prevent migration. `pg_textsearch` SHALL be the production BM25 path, replacing the ParadeDB `pg_search` path proposed in `update-cnpg-pg18-and-search-extension-strategy`, because pg_search is AGPL-licensed and was never shipped.

#### Scenario: Extension loads
- **WHEN** a pod starts with `pg_textsearch` in `shared_preload_libraries` and a privileged role runs `CREATE EXTENSION IF NOT EXISTS pg_textsearch;`
- **THEN** the command succeeds without downloading packages at runtime

#### Scenario: Migration before rollout
- **WHEN** the extension is missing or has not been preloaded
- **THEN** the migration skips extension and BM25 index creation and completes successfully

#### Scenario: Replica switchover
- **WHEN** a CNPG standby is promoted after docs were loaded on the old primary
- **THEN** BM25 docs search on the new primary returns the same results without an index rebuild
