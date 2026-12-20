## 1. Approval and prerequisites
- [ ] 1.1 Get approval for the proposal, including overriding the ParadeDB BM25 path. Reconcile `update-cnpg-pg18-and-search-extension-strategy` before archiving either change.
- [ ] 1.2 Land `refactor-product-documentation` so `docs/docs` contains no internal or customer-specific pages.

## 2. Docs bundle
- [ ] 2.1 Add `docs/assistant-denylist.txt` and `//docs:docs_bundle`. The target reads `docs/docs` only, resolves Docusaurus URLs, skips draft, unlisted and `assistant: false` pages, chunks by heading and writes the manifest. Test URL resolution, the skips, denylist failures and stable chunk keys.
- [ ] 2.2 Build the bundle in `docs-pages.yml` and fail on URLs missing from the built `sitemap.xml`.
- [ ] 2.3 Include the bundle in the core-elx image. Upload `docs-bundle-<version>.tar` in `release.yml` and add it to the required release assets.

## 3. Developer portal (carverauto/developer)
- [ ] 3.1 Add `mix docs.bundle`, which uses the portal's content loader and routes, and attach its output to developer releases.
- [ ] 3.2 Pin the developer bundle in `MODULE.bazel` (`http_file` with `sha256`) and pack it with the product bundle.

## 4. CNPG
- [ ] 4.1 Build `pg_textsearch` from a pinned release in `cnpg_image.bzl` with the ABI check. Add the extension migration.
- [ ] 4.2 On staging CNPG, prove that BM25 indexes survive a standby switchover without a rebuild. Block launch if they don't.

## 5. Core
- [ ] 5.1 Add migrations for `platform.doc_bundles` and `platform.doc_chunks`, with BM25 indexes on body and title and a nullable `vector(1024)` with an HNSW index.
- [ ] 5.2 Add `ServiceRadar.Docs.BundleLoader`: an advisory-locked, per-source transaction, upsert and delete by chunk key, embeddings kept on an unchanged hash, a health warning on failure. Test concurrent replicas, downgrade, a failed load keeping the old docs, and an unchanged checksum skipping the load.
- [ ] 5.3 Add `ServiceRadar.Docs.search/2` with BM25 ranking, title weighting, the built-in full-text fallback and health reporting, plus input caps. Test ranking on a fixture bundle and the fallback with the extension missing.
- [ ] 5.4 Add the embeddings endpoint config, the Oban embedding job (batches, backoff, re-embed on model change) and reciprocal rank fusion with a 2-second query-embedding timeout. Test that BM25-only results are unchanged with no endpoint.

## 6. Surfaces
- [ ] 6.1 Add the `search_docs` MCP tool and update the MCP instructions. Test access without SRQL permissions, rate limits and audit entries.
- [ ] 6.2 Add `POST /api/v1/docs/search` with the `docs.search` single-route scope (#7536 mechanism). Test refusal on other routes and per-client limits.
- [ ] 6.3 Issue the serviceradar-web `docs.search` client on demo and store it in a Secret.

## 7. Docs and follow-ups
- [ ] 7.1 Document docs search, the embeddings config and the bundle in `docs/docs`.
- [ ] 7.2 Follow-up: an `embeddings` operation on the shared GPU gateway for demo (serviceradar-commercial).
- [ ] 7.3 Follow-up: an in-product assistant built on `ServiceRadar.Docs.search/2`.
