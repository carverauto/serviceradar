# Change: Ship product docs with each release and search them from CNPG

## Why

Assistants need our docs to give useful answers about ServiceRadar. That covers the serviceradar.cloud site assistant (serviceradar-web `add-site-assistant`), MCP clients such as Claude or a customer's own agent, and a future in-product assistant. Today the only docs search is `lookup_srql_docs`, a keyword lookup over the SRQL manuals.

The rest of the docs live on docs.serviceradar.cloud and developer.serviceradar.cloud. An installed ServiceRadar can't search either site, and air-gapped installs can't reach them at all. Shipping the docs with each release keeps answers on the version the customer runs.

## What Changes

- **[Docs bundle](specs/docs-retrieval/spec.md#requirement-release-docs-bundle).**
  - A Bazel target builds a chunked bundle from the published docs at the release commit. Page content comes from `docs/docs` only, never the internal runbooks elsewhere under `docs/`. The sidebar definition is read as navigation metadata.
  - The release ships it in the core image and attaches it to the GitHub release.
  - The bundle build rejects denylisted content. On docs pull requests, `docs-pages.yml` checks bundle URLs against the sitemap built from the same revision.
- **[Developer portal as a second source](specs/docs-retrieval/spec.md#requirement-developer-portal-bundle).**
  - `carverauto/developer` builds a bundle in the same format and publishes it with its releases.
  - ServiceRadar pins it by version and checksum and ships it alongside its own docs.
- **[Installed into CNPG](specs/docs-retrieval/spec.md#requirement-bundle-installation).**
  - On startup, after migrations, core loads any bundle whose checksum changed into shared `platform` tables. Docs are reference data, so they are not stored per tenant.
  - The load is idempotent across replicas, and it handles downgrades.
- **[BM25 search with pg_textsearch](specs/cnpg/spec.md).**
  - The CNPG image gains `pg_textsearch`, which is PostgreSQL-licensed and reached v1.0 GA.
  - [Keyword ranking](specs/docs-retrieval/spec.md#requirement-bm25-docs-search) depends on extension availability.
  - **This overrides** the ParadeDB (`pg_search`) production path chosen in `update-cnpg-pg18-and-search-extension-strategy`. ParadeDB is AGPL, which is a problem for an image we ship to customers, and it was never added to the image.
- **[Optional hybrid search](specs/docs-retrieval/spec.md#requirement-optional-embedding-search).** When an OpenAI-compatible embeddings endpoint is configured, an Oban job embeds the chunks into pgvector and queries combine keyword and vector results. Without an endpoint, search uses keyword ranking alone. The endpoint token is stored in the unified CNPG credential model.
- **[Search surfaces](specs/docs-retrieval/spec.md#requirement-docs-search-api).**
  - The [`search_docs` MCP tool](specs/mcp/spec.md) and its navigation tools call the shared core API through Ash actions.
  - The planned `POST /api/v1/docs/search` route will expose the same search to service clients such as the serviceradar.cloud assistant with a `docs.search`-only credential.
  - `lookup_srql_docs` stays.
- **[Docs tree](specs/docs-retrieval/spec.md#requirement-docs-tree-navigation).** This follows PageIndex's idea without its library. Bundles keep the sidebar and heading tree, including pages the sidebar lists in several places, with page summaries. Search can return whole sections, and MCP gains `docs_outline` and `read_doc_section`, so clients can walk the tree with their own model. No LLM runs at build or query time on our side.
- **Out of scope:** an in-product assistant UI and an LLM chat endpoint (a later change), and search over tenant data.

## Impact

- **Affected specs:** new `docs-retrieval`; ADDED requirements in `mcp` and `cnpg`.
- **Supersedes:** the "Production BM25 extension path is explicitly defined" requirement in [update-cnpg-pg18-and-search-extension-strategy](../update-cnpg-pg18-and-search-extension-strategy/proposal.md).
- **Depends on:**
  - [refactor-product-documentation](../refactor-product-documentation/proposal.md), which removes internal and customer-specific pages from `docs/docs`. The bundle must not ship before that lands.
  - The scoped single-route credential mechanism from [#7536](https://github.com/carverauto/serviceradar/issues/7536), reused for `docs.search`.
- **Affected code:** `docs/BUILD.bazel` (bundle target), `docs/sidebars.ts` (items move to `docs/sidebars.json`), `docker/images/cnpg_image.bzl` and `MODULE.bazel` (pg_textsearch build, developer bundle pin), core-elx image contents, `serviceradar_core` (docs tables, loader, search API, embedding job, embeddings settings and credential usage), `web-ng` (MCP tool, API route, scoped credential), `.github/workflows/release.yml` and `docs-pages.yml` (release asset, URL check), `build/ci/detect_docs_only.py` and its tests (`docs/docs/**`, `docs/sidebars.json` and the denylist become build inputs), and the workflow `paths:` filters derived from it.
- **Other repos:** `carverauto/developer` (bundle task and release asset); serviceradar-web consumes the search API.
