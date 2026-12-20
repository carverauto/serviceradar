## Context

The public docs are `docs/docs` (Docusaurus, published to docs.serviceradar.cloud by `docs-pages.yml`). Only `docs/docs` supplies page content. The site sidebar supplies navigation metadata. Internal runbooks and plans elsewhere under `docs/` must never ship in the bundle. The developer portal (`carverauto/developer`) keeps its docs in `priv/content/docs/v2`.

Releases are tag-gated in `release.yml`, which builds every image with Bazel. CNPG runs our own image (PostgreSQL 18 with TimescaleDB, AGE, PostGIS and pgvector 0.8). The existing deployment pins predate the BM25 layer. The MCP server (AshAi, `/mcp`) offers `lookup_srql_docs`, an in-memory keyword lookup over the SRQL manuals.

## Goals and non-goals

**Goals:**
- Every release carries searchable docs that match its version, with no network needed at runtime.
- One search implementation serves MCP, service clients and a future in-product assistant.
- Keyword ranking everywhere, and better recall where an embedding model is available.

**Non-goals:**
- An in-product chat UI or LLM endpoint.
- Indexing tenant data.
- Replacing `lookup_srql_docs`.
- Live crawling of the public sites.

## Decisions

### Bundle format

A bundle is a tar file with two members:
- `manifest.json`, with these fields:
  - `source`: `serviceradar-docs` or `developer-portal`.
  - `version` and `commit`.
  - `format`: starts at 1.
  - `chunk_count`.
  - `sha256` of the chunks file.
- `chunks.ndjson`. Each line has these fields:
  - `chunk_key`: the URL, heading anchor and segment number, for example `<url>#<anchor>:2`. Segments count from 1 in document order within a section, and a section that isn't split has only segment 1. Text before a page's first heading has an empty anchor. Keys are unique within a bundle, and the same input always yields the same keys.
  - `url` and `title`.
  - `heading_path`.
  - `body`: plain text, with MDX/JSX components removed and code blocks kept.
  - `content_hash`.
  - `node_id`, `parent_id`, `position`, `sidebar_placements` and, for page nodes, `summary`. See [Docs tree and section reads](#docs-tree-and-section-reads).

Chunks split at headings and target roughly 300-500 tokens. Long sections split at paragraph boundaries, and each piece is a numbered segment of that section. A typical bundle holds a few thousand chunks and a few MB.

### Building the serviceradar docs bundle

`//docs:docs_bundle` is a hermetic Bazel genrule. All page content comes from `docs/docs/**`. The only other inputs are build metadata: the sidebar and the denylist.
- It reads the sidebar from `docs/sidebars.json`. The sidebar items move there from `docs/sidebars.ts`, which imports them, so the site and the bundle share one definition and the builder needs no Node.
- It resolves each page's published URL the same way Docusaurus does: frontmatter `slug`, `id`, then the path, under `routeBasePath`.
- It skips pages marked `draft: true` or `unlisted: true`.
- It fails if any chunk, including its summary and sidebar labels, matches the internal-content denylist in `docs/assistant-denylist.txt`. The list covers internal hostnames, the `demo` namespace, lab addresses and personal usernames. This guards against the kind of content `refactor-product-documentation` is cleaning up.

`docs-pages.yml` already builds the site on pull requests. It also builds the bundle and fails if any bundle URL is missing from the built `sitemap.xml`. That keeps citations from going stale without putting Node into Bazel.

`docs/docs/**`, `docs/sidebars.json` and the denylist become inputs to the core-elx image, so a change to them is no longer docs-only. All three are added to `BUILD_INPUT_PATTERNS` in `build/ci/detect_docs_only.py`, and the workflow `paths:` filters derived from it are regenerated. Pull requests that edit published docs then run full CI, which is the cost of shipping those docs in an image. Existing exceptions in `BUILD_INPUT_PATTERNS` still apply.

The release changes in three places:
- The core-elx image includes the bundle under `priv/docs_bundles/`. That puts it in the same Bazel image graph that `release.yml` already builds, signs and promotes, so no separate docs workflow is needed.
- `release.yml` uploads the bundle as a release asset, `docs-bundle-<version>.tar`, before publishing the draft release. It's added to the required-assets check.
- `scripts/cut-release.sh` needs no change, because the bundle comes from the tagged commit.

### Developer portal bundle

`carverauto/developer` gains a `mix docs.bundle` task. It reads the portal's own content loader and routes and emits the same format with `source: developer-portal`. The developer release workflow attaches the bundle to its GitHub release. ServiceRadar pins that asset in `MODULE.bazel` (`http_file` with `sha256`) and packs it next to the product bundle. Bumping the pin is an ordinary operational PR.

### Installing into CNPG

The tables hold deployment-wide reference data in the `platform` schema, following the precedent of the provider and OUI datasets.

`platform.doc_bundles` has these columns:
- `source` (primary key).
- `version`, `commit`, `sha256`.
- `chunk_count` and `loaded_at`.

`platform.doc_chunks` has these columns:
- `id`, `source`, `chunk_key` (unique together with `source`).
- `url`, `title`, `heading_path`, `body`, `content_hash`.
- `node_id`, `parent_id`, `position`, `sidebar_placements`, `summary`.
- `embedding vector(1024)` (nullable) and `embedding_model` (nullable).
- `updated_at`.

After migrations, core runs `ServiceRadar.Docs.BundleLoader` under a transaction-scoped advisory lock. For each shipped bundle whose `sha256` differs from the stored one, it does the following in a single transaction:
1. Upserts chunks by `(source, chunk_key)`. Changed rows keep their embedding only if `content_hash` is unchanged.
2. Deletes keys missing from the bundle.
3. Updates `doc_bundles`.

Other replicas see the stored checksum and skip the load. A downgrade ships a different checksum, so the older docs load the same way. A failed load rolls back and leaves the previous docs searchable. It reports a health warning and does not block startup.

### BM25 with pg_textsearch

`pg_textsearch` is built from source in `cnpg_image.bzl` the same way TimescaleDB and AGE are: pinned to a release tag and checked by `check_extension_abi.py`. The [conditional migration](specs/cnpg/spec.md) creates a BM25 index on `doc_chunks.body` with the English text config. Titles get a separate BM25 index, and the two scores are combined with a fixed title weight.

Reasons for pg_textsearch:
- It is PostgreSQL-licensed and reached v1.0 GA.
- It comes from the vendor of the TimescaleDB we already ship.
- It runs inside the database we already operate.

ParadeDB `pg_search` ranks well, but it is AGPL. That is a problem for an image customers run, and it was never added to the image.

**Risk:** reports disagree on whether pg_textsearch indexes replicate through WAL to physical standbys. CNPG failover depends on that, so the task list proves it on a replica switchover before launch.

Publish the image under a new tag before updating the digest pins in Helm, Docker Compose, the SRQL fixture cluster and the localhost environment. Only add `pg_textsearch` to `shared_preload_libraries` where the selected image contains the library. PostgreSQL cannot start otherwise. Until rollout, use the [keyword fallback](specs/docs-retrieval/spec.md#requirement-bm25-docs-search).

### Docs tree and section reads

PageIndex (VectifyAI) showed that answers improve when retrieval follows a document's table of contents and reads whole sections, instead of matching isolated fragments. PageIndex builds that tree with an LLM and walks it with an LLM agent, so every question costs several model calls. It also runs as a Python service that keeps its index on disk. We take the idea, not the library. Our docs already have a tree (the Docusaurus sidebar plus headings), so it costs nothing to build. MCP clients bring their own model to walk it.

- **Tree in the bundle.** Each chunk records `node_id` (stable: the URL plus heading anchor, shared by all segments of a section), `parent_id` (the enclosing heading or page, empty for a page node) and `position` (document order within the page). Each page node carries the page's frontmatter `description` as its summary, falling back to the first paragraph. No LLM runs at build time. The loader stores these on `platform.doc_chunks`.
- **Sidebar placements.** The sidebar can list a page more than once: Cloud Quickstart is under both Start Here and Deploy. Each chunk therefore records `sidebar_placements`, a list with the category path and sidebar order of every place its page appears. Placements are metadata on a single set of chunks, so a page listed twice is still stored, indexed and embedded once. The builder implements the [release sidebar requirement](specs/docs-retrieval/spec.md#requirement-release-docs-bundle) with `--require-sidebar`. Without that flag, pages missing from the sidebar have an empty list. The developer portal fills the same field from its own navigation.
- **Section expansion.** `ServiceRadar.Docs.search/2` takes `expand: :section`. Each hit is replaced by the full section it belongs to: the hit's heading node plus its child nodes, deduplicated across hits and capped at 4,000 characters per section. An expanded hit has the same fields as an ordinary one, with the section's own `node_id` and URL. The 4,000-character cap replaces the 2,000-character cap on ordinary hits. The site assistant uses this, so it reads whole sections in a single model call per turn.
- **Outline and section reads.** `ServiceRadar.Docs.outline/1` returns the tree for one source, or for one page and its descendants: node IDs, titles, summaries and URLs, without bodies. A source outline shows a page under each of its sidebar placements with the same node ID, and lists pages without a placement at the top level. `ServiceRadar.Docs.read_section/1` returns one node with its descendants' text, capped at 8,000 characters, with a `truncated` flag and the IDs of the child nodes left out.

### Optional embeddings

Embeddings use an OpenAI-compatible embeddings endpoint, configured with a URL, a model id, an optional token credential, and 1,024 dimensions. Embeddings are reduced to 1,024 dimensions so pgvector HNSW can index them.

The token is a third-party integration credential, so it uses the unified CNPG credential model. It is stored encrypted in `platform.network_credential_secrets` and managed in the credentials settings area. The embeddings settings record references it directly through a restrictive foreign key, and that reference appears in the credential-usage inventory, the guarded-deletion checks and the usage links. Kubernetes Secrets, Helm values and environment variables never hold it. They stay reserved for ServiceRadar's own internal services.

An Oban job embeds every chunk whose `embedding` is null or whose `embedding_model` differs from the configured model. It runs in batches, with rate limits and backoff. An HNSW index serves cosine queries.

At query time:
1. The query is embedded with a 2-second timeout.
2. The top 50 vector results and the top 50 keyword results are merged by reciprocal rank fusion (k = 60).
3. If no endpoint is configured, the model doesn't match, or the call fails, the query uses keyword ranking alone.

Embeddings are computed in each installation, not at build time, so CI needs no model and a bundle never depends on one.

For demo, the candidate model is the Qwen3-Embedding-4B already deployed (scaled to zero) in the `llm` namespace, served through the shared GPU gateway once it offers an `embeddings` operation. Until then, demo uses keyword ranking alone.

### Search surfaces

The search action is `ServiceRadar.Docs.search/2`. Its inputs are a query of at most 500 characters and a limit of at most 10. It always searches every installed source. Each hit returns:
- `node_id`, which `read_section/1` accepts.
- `source`, `title`, `heading_path`.
- `url`, `score`.
- `text`: the chunk body, capped at 2,000 characters, or the whole section, capped at 4,000 characters, with `expand: :section`.

Surfaces:
- **MCP `search_docs`:** available to any authenticated MCP user, because docs are public. It doesn't require SRQL permissions, and it shares the MCP rate limits and audit logging. The MCP instructions point docs questions to it and keep `lookup_srql_docs` for SRQL syntax.
- **`POST /api/v1/docs/search`:** uses the single-route credential mechanism from #7536 to enforce the [docs search API requirements](specs/docs-retrieval/spec.md#requirement-docs-search-api). The serviceradar.cloud assistant calls the demo instance with such a client.

## Rollout

1. Land `refactor-product-documentation`. Add the denylist and the bundle target, with the sitemap check in docs PRs.
2. Add pg_textsearch to the image, and prove replication and switchover on staging CNPG.
3. Ship tables, the loader and BM25 search behind the MCP tool, and verify on demo.
4. Add the developer bundle pin, the API route and the scoped credential. Issue the serviceradar-web client.
5. Embeddings, once the shared gateway offers an embeddings operation.

To roll back: the tables are additive, and turning off the tool and the route leaves the docs unused.

## Open questions

- Should the bundle also include the SRQL manuals that `lookup_srql_docs` uses, so `search_docs` covers them too?
