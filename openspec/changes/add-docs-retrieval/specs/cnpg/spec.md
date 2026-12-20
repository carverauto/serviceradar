## ADDED Requirements

### Requirement: CNPG image ships pg_textsearch for BM25
The CNPG image SHALL build `pg_textsearch` from a pinned release and verify it with the extension ABI check. A migration SHALL create the extension. `pg_textsearch` SHALL be the production BM25 path, replacing the ParadeDB `pg_search` path proposed in `update-cnpg-pg18-and-search-extension-strategy`, because pg_search is AGPL-licensed and was never shipped.

#### Scenario: Extension loads
- **WHEN** a pod starts from the CNPG image and `CREATE EXTENSION IF NOT EXISTS pg_textsearch;` runs
- **THEN** the command succeeds without downloading packages at runtime

#### Scenario: Replica switchover
- **WHEN** a CNPG standby is promoted after docs were loaded on the old primary
- **THEN** BM25 docs search on the new primary returns the same results without an index rebuild
