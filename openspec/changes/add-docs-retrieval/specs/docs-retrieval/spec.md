## ADDED Requirements

### Requirement: Release docs bundle
Each release SHALL build a docs bundle at the release commit, with page content from `docs/docs` and from no other path. The release build and docs pull request check SHALL read navigation metadata from the published site's sidebar definition and fail if any published page under `docs/docs` has no sidebar placement. The bundle SHALL hold a manifest (source, version, commit, format, chunk count, checksum) and heading-based chunks, each with a key, published URL, title, heading path and plain-text body. A chunk key SHALL combine the URL, heading anchor and segment number within the section, SHALL be unique within the bundle, and SHALL be identical across builds of the same input. The core-elx image SHALL include the bundle, and the GitHub release SHALL carry it as a required asset. The build SHALL skip pages marked draft or unlisted, and SHALL fail when a chunk, including its summary and sidebar labels, matches the internal-content denylist. CI SHALL treat the bundle's inputs as build inputs, not as docs-only paths.

#### Scenario: Internal runbook outside docs/docs
- **WHEN** a release is built
- **THEN** no page content from outside `docs/docs`, such as `docs/spire-migration-runbook.md`, appears in the bundle

#### Scenario: Denylisted content
- **WHEN** a published page contains an internal hostname or lab address on the denylist
- **THEN** the bundle build fails and names the page

#### Scenario: Long section
- **WHEN** a section is split into several chunks
- **THEN** each chunk has a distinct key, and installing the bundle stores all of them

#### Scenario: Pull request edits only a published page
- **WHEN** a pull request changes only a file under `docs/docs`
- **THEN** full CI runs, because the file is part of the core-elx image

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
Docs search SHALL use BM25 when it detects preloaded `pg_textsearch` and both body and title indexes. Otherwise it SHALL use `ts_rank_cd` over the English text vectors and report a `docs-search` health warning. Both modes SHALL match any query term and rank by `body_score + 1.5 * title_score` before applying the result limit.

Operators MUST drop both BM25 indexes while `pg_textsearch` is still loaded before disabling preload or switching to an image without the library. The application SHALL NOT drop these indexes.

#### Scenario: Disable BM25
- **WHEN** an operator drops both BM25 indexes and then restarts PostgreSQL without preloading `pg_textsearch`
- **THEN** docs search returns matching pages ranked with `ts_rank_cd`

#### Scenario: Keyword question
- **WHEN** a client searches "configure RUM for a website"
- **THEN** the top results include the RUM instrumentation docs, each with its published URL

#### Scenario: Application role without server settings access
- **WHEN** `pg_textsearch` is preloaded, both indexes exist, and the application role is not a member of `pg_read_all_settings`
- **THEN** docs search ranks with BM25

### Requirement: Optional embedding search
When an OpenAI-compatible embeddings endpoint is configured, a background job SHALL embed every chunk whose embedding is missing or was produced by a different model, at 1,024 dimensions. Queries SHALL then combine vector and keyword results by reciprocal rank fusion. Without an endpoint, with a model mismatch, or when the query embedding fails or exceeds 2 seconds, search SHALL use keyword ranking alone. The endpoint token SHALL be stored in the unified CNPG credential model and SHALL NOT come from Kubernetes Secrets, Helm values or environment variables.

#### Scenario: No embedding endpoint
- **WHEN** an air-gapped installation has no embeddings endpoint
- **THEN** docs search works with keyword ranking alone and makes no outbound request

#### Scenario: Credential in use
- **WHEN** an operator tries to delete the credential the embeddings settings reference
- **THEN** the deletion is refused and the credential's usage view links to the embeddings settings

#### Scenario: Model changed
- **WHEN** the configured embedding model changes
- **THEN** queries use keyword ranking alone until the job has re-embedded the chunks

### Requirement: Docs search API
`ServiceRadar.Docs.search/2` SHALL accept a query of at most 500 characters and a limit of at most 10, and SHALL search every installed source. It SHALL return node ID, source, title, heading path, URL, score and text for each hit. `ServiceRadar.Docs.read_section/1` SHALL accept the returned node ID. Text SHALL be capped at 2,000 characters for an ordinary hit and at 4,000 characters for a section-expanded hit. `POST /api/v1/docs/search` SHALL accept only OAuth client-credentials tokens whose sole scope is `docs.search`. A `docs.search` token SHALL be refused on every other route. The route SHALL be rate limited per client. Docs tables SHALL hold no tenant data.

#### Scenario: Docs token used elsewhere
- **WHEN** a `docs.search` token calls `/api/query` or `/mcp`
- **THEN** ServiceRadar returns 401 or 403

#### Scenario: Over-long query
- **WHEN** a query exceeds 500 characters or asks for more than 10 results
- **THEN** the request is rejected with a validation error

### Requirement: Docs tree navigation
Bundles SHALL record each chunk's stable node ID, parent node, position within the page and every sidebar placement of its page. A page with several placements SHALL be stored and searched once. Each page SHALL carry its frontmatter description, or its first paragraph, as its summary. `ServiceRadar.Docs.outline/1` SHALL return the tree for a source, page or heading, without bodies, and SHALL show a page under each of its sidebar placements with the same node ID. `ServiceRadar.Docs.read_section/1` SHALL return a node and its descendants' text, capped at 8,000 characters, with a truncation flag and the IDs of all nodes that did not fit in full. No LLM SHALL run to build the tree.

#### Scenario: Agent walks the tree
- **WHEN** a client reads the outline for the serviceradar docs and then reads the RUM instrumentation section by its node ID
- **THEN** it receives the section's full text with its published URL

#### Scenario: Page listed twice in the sidebar
- **WHEN** the sidebar lists one page under two categories
- **THEN** the source outline shows it under both with the same node ID, and search returns each of its chunks at most once

#### Scenario: Oversized section
- **WHEN** a requested section exceeds 8,000 characters
- **THEN** the response is truncated, sets the truncation flag and lists the partially returned node, if any, and all subsequent omitted nodes by ID

### Requirement: Section-expanded search
`ServiceRadar.Docs.search/2` SHALL accept `expand: :section`, which replaces each hit with its full section (the hit's heading node and its children), deduplicated across hits and capped at 4,000 characters per section. An expanded hit SHALL carry the node ID and URL of the section it returns.

#### Scenario: Two hits in one section
- **WHEN** two top hits fall under the same heading
- **THEN** the expanded results contain that section once, with its node ID

#### Scenario: Section longer than an ordinary hit
- **WHEN** an expanded hit's section is 3,000 characters long
- **THEN** its full text is returned
