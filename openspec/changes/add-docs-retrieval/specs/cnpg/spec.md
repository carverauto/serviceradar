## ADDED Requirements

### Requirement: CNPG image ships pg_textsearch for BM25
The CNPG image SHALL build `pg_textsearch` from a pinned release and verify it with the extension ABI check. The migration SHALL create the extension and BM25 indexes only when the extension is available and preloaded. `pg_textsearch` SHALL be the production BM25 path, replacing the ParadeDB `pg_search` path proposed in `update-cnpg-pg18-and-search-extension-strategy`, because pg_search is AGPL-licensed and was never shipped.

#### Scenario: Extension loads
- **GIVEN** the running image includes `pg_textsearch` and PostgreSQL has preloaded it
- **WHEN** `CREATE EXTENSION IF NOT EXISTS pg_textsearch;` runs
- **THEN** the command succeeds without downloading packages at runtime

#### Scenario: Migration before rollout
- **WHEN** the extension is missing or has not been preloaded
- **THEN** the migration skips extension and BM25 index creation and completes successfully

#### Scenario: Replica switchover
- **WHEN** a CNPG standby is promoted after docs were loaded on the old primary
- **THEN** BM25 docs search on the new primary returns the same results without an index rebuild
