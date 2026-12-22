## 1. Approval and prerequisites
- [x] 1.1 Get approval for the proposal, including overriding the ParadeDB BM25 path. Reconcile `update-cnpg-pg18-and-search-extension-strategy` before archiving either change.
- [ ] 1.2 Land `refactor-product-documentation` so `docs/docs` contains no internal or customer-specific pages.

## 2. Docs bundle
- [x] 2.1 Add `docs/assistant-denylist.txt` and `//docs:docs_bundle`. The target takes page content from `docs/docs` only, resolves Docusaurus URLs, skips draft and unlisted pages, chunks by heading with numbered segments and writes the manifest. Test URL resolution, the skips, denylist failures, and that a section split into several chunks gets unique keys that are identical across builds.
- [x] 2.2 Build the bundle in `docs-pages.yml` and fail on URLs missing from the built `sitemap.xml`.
- [x] 2.3 Include the bundle in the core-elx image. Upload `docs-bundle-<version>.tar` in `release.yml` and add it to the required release assets.
- [x] 2.4 In the same change as 2.3, add `docs/docs/**`, `docs/sidebars.json` and `docs/assistant-denylist.txt` to `BUILD_INPUT_PATTERNS` in `build/ci/detect_docs_only.py`. Regenerate the workflow `paths:` filters with `--print-github-paths`. Update `detect_docs_only_test.py` and pass `//build/contracts:docs_only_ci_contract_test`.

## 3. Developer portal (carverauto/developer)
- [ ] 3.1 Add `mix docs.bundle`, which uses the portal's content loader and routes, and attach its output to developer releases.
- [ ] 3.2 Pin the developer bundle in `MODULE.bazel` (`http_file` with `sha256`) and pack it with the product bundle.

## 4. CNPG
- [x] 4.1a Build `pg_textsearch` from a pinned release in `cnpg_image.bzl` with the ABI check.
- [ ] 4.1b Publish the image and roll out the digest pins and preload settings per the [CNPG rollout](design.md#bm25-with-pg_textsearch).
- [x] 4.1c Add the [conditional extension migration](specs/cnpg/spec.md).
- [x] 4.2 On staging CNPG, prove that BM25 indexes survive a standby switchover without a rebuild. Block launch if they don't.
  - Proved on a throwaway two-instance cluster with the 18.4.0-sr5 image and demo's 2,174 doc chunks (2026-12-21). The standby returned the same results as the primary for 100 queries, and again after it was promoted, with unchanged index relfilenodes. A row written after promotion was found through the index on both nodes.

## 5. Core
- [x] 5.1 Add migrations for `platform.doc_bundles` and `platform.doc_chunks`, with [conditional BM25 indexes](specs/cnpg/spec.md) on body and title and a nullable `vector(1024)` with an HNSW index.
- [x] 5.2 Add `ServiceRadar.Docs.BundleLoader`: an advisory-locked, per-source transaction, upsert and delete by chunk key, embeddings kept on an unchanged hash, a health warning on failure. Test every segment of a split section being stored, concurrent replicas, downgrade, a failed load keeping the old docs, and an unchanged checksum skipping the load.
- [x] 5.3 Add `ServiceRadar.Docs.search/2` with [keyword ranking and fallback](specs/docs-retrieval/spec.md#requirement-bm25-docs-search), title weighting, input caps, a node ID on each hit and the 2,000-character cap on ordinary hits. Test ranking on a fixture bundle with both sources.
- [ ] 5.4 Add the embeddings endpoint settings, with the token in `platform.network_credential_secrets` behind a restrictive foreign key and included in the credential-usage inventory, guarded-deletion checks and usage links. Add the Oban embedding job (batches, backoff, re-embed on model change) and reciprocal rank fusion with a 2-second query-embedding timeout. Test that keyword-only results are unchanged with no endpoint, and that a credential in use can't be deleted.

## 6. Surfaces
- [x] 6.1 Add the `search_docs` MCP tool and update the MCP instructions. Test node IDs in results, access without SRQL permissions, rate limits and audit entries.
- [x] 6.2 Add `POST /api/v1/docs/search` with the `docs.search` single-route scope (#7536 mechanism). Test refusal on other routes and per-client limits.
- [ ] 6.3 Issue the serviceradar-web `docs.search` client on demo and store it in a Secret.

## 7. Docs and follow-ups
- [ ] 7.1 Document docs search, the embeddings config (including creating its token in the credentials settings area) and the bundle in `docs/docs`.
- [ ] 7.2 Follow-up: an `embeddings` operation on the shared GPU gateway for demo (serviceradar-commercial).
- [ ] 7.3 Follow-up: an in-product assistant built on `ServiceRadar.Docs.search/2`.

## 8. Docs tree
- [ ] 8.1 (Product bundle complete. Developer portal bundle pending.) Move the sidebar items to `docs/sidebars.json`, imported by `docs/sidebars.ts`, before 2.4. Record node ID, parent, position, sidebar placements and page summary in both bundle builders. Test stable node IDs across rebuilds, the summary fallback, a denylisted sidebar label failing the build, and a page with two placements producing one set of chunks.
- [x] 8.2 Add `ServiceRadar.Docs.outline/1`, `read_section/1` and `expand: :section` with the caps and deduplication. Test truncation, duplicate hits in one section, a section between 2,000 and 4,000 characters returned whole, and a page with two placements in the outline.
- [x] 8.3 Add the `docs_outline` and `read_doc_section` MCP tools and update the MCP instructions. Test passing a node ID from ordinary and expanded `search_docs` hits to `read_doc_section`.
- [x] 8.4 Store node ID, parent, position, sidebar placements and page summary in `platform.doc_chunks`, and refuse bundles where they are missing or invalid.
