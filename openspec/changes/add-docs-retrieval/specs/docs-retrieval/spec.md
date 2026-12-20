## ADDED Requirements

### Requirement: Release docs bundle
Each release SHALL build a docs bundle from `docs/docs` at the release commit and from no other path. The bundle SHALL hold a manifest (source, version, commit, format, chunk count, checksum) and heading-based chunks, each with a stable key, published URL, title, heading path and plain-text body. The core-elx image SHALL include the bundle, and the GitHub release SHALL carry it as a required asset. The build SHALL skip pages marked draft, unlisted or `assistant: false`, and SHALL fail when a chunk matches the internal-content denylist.

#### Scenario: Internal runbook outside docs/docs
- **WHEN** a release is built
- **THEN** no file outside `docs/docs`, such as `docs/spire-migration-runbook.md`, appears in the bundle

#### Scenario: Denylisted content
- **WHEN** a published page contains an internal hostname or lab address on the denylist
- **THEN** the bundle build fails and names the page

#### Scenario: Stale citation
- **WHEN** a docs pull request produces a bundle URL that is missing from the built site's `sitemap.xml`
- **THEN** the docs workflow fails

### Requirement: Developer portal bundle
The developer portal SHALL publish a bundle in the same format with source `developer-portal` on its releases. ServiceRadar SHALL pin that bundle by version and SHA-256 and ship it with the product docs bundle.

#### Scenario: Pin mismatch
- **WHEN** the downloaded developer bundle does not match the pinned checksum
- **THEN** the build fails

### Requirement: Bundle installation
After migrations, core SHALL load every shipped bundle whose checksum differs from the stored one into shared `platform` docs tables. Each source SHALL load in one transaction under an advisory lock, upserting by chunk key and deleting keys the bundle no longer contains. A failed load SHALL leave the previous docs searchable and report a health warning without blocking startup.

#### Scenario: Several replicas start together
- **WHEN** several core replicas start with the same new bundle
- **THEN** one replica loads it and the others skip it because the stored checksum matches

#### Scenario: Downgrade
- **WHEN** an older release starts against a database holding newer docs
- **THEN** the older bundle replaces them

#### Scenario: Unchanged chunk keeps its embedding
- **WHEN** a new bundle contains a chunk whose content hash is unchanged
- **THEN** its stored embedding is kept

### Requirement: BM25 docs search
Docs search SHALL rank chunks with BM25 through `pg_textsearch` indexes on body and title. If the extension is unavailable, search SHALL fall back to Postgres full-text ranking and report degraded ranking in health.

#### Scenario: Keyword question
- **WHEN** a client searches "configure RUM for a website"
- **THEN** the top results include the RUM instrumentation docs, each with its published URL

#### Scenario: Extension missing
- **WHEN** the database lacks `pg_textsearch`
- **THEN** search still returns results ranked by built-in full-text search and health reports degraded ranking

### Requirement: Optional embedding search
When an OpenAI-compatible embeddings endpoint is configured, a background job SHALL embed every chunk whose embedding is missing or was produced by a different model, at 1,024 dimensions. Queries SHALL then combine vector and BM25 results by reciprocal rank fusion. Without an endpoint, with a model mismatch, or when the query embedding fails or exceeds 2 seconds, search SHALL use BM25 alone.

#### Scenario: No embedding endpoint
- **WHEN** an air-gapped installation has no embeddings endpoint
- **THEN** docs search works with BM25 only and makes no outbound request

#### Scenario: Model changed
- **WHEN** the configured embedding model changes
- **THEN** queries use BM25 only until the job has re-embedded the chunks

### Requirement: Docs search API
`ServiceRadar.Docs.search/2` SHALL accept a query of at most 500 characters, an optional source filter, and a limit of at most 10. It SHALL return source, title, heading path, URL, score and text capped at 2,000 characters for each hit. `POST /api/v1/docs/search` SHALL accept only client-credentials tokens holding the `docs.search` scope. A `docs.search` token SHALL be refused on every other route. The route SHALL be rate limited per client. Docs tables SHALL hold no tenant data.

#### Scenario: Docs token used elsewhere
- **WHEN** a `docs.search` token calls `/api/query` or `/mcp`
- **THEN** ServiceRadar returns 401 or 403

#### Scenario: Over-long query
- **WHEN** a query exceeds 500 characters or asks for more than 10 results
- **THEN** the request is rejected with a validation error
