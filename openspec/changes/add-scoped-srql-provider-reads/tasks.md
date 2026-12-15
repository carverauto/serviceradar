## 1. Translation and execution

- [ ] 1.1 Add canonical entities, closed field metadata, the `history:true` control token and a versioned scoped plan in Rust. Test invalid filters, ambiguous plans, time bounds, sorting, count modes, unsupported standalone execution, history without exactly one `case_id`, history with aggregates, `revision:` in latest mode, and `history` on other entities keeping its current handling.
- [ ] 1.2 Bypass offset and keyset cursor decode and mint for provider plans in rust/srql. Test that a provider plan accepts an opaque cursor unchanged and returns no next or previous cursor, and that existing entity cursors are unaffected.
- [ ] 1.3 Add permissions and a disabled-by-default adapter contract. Test missing scope, revoked rights, disabled and unavailable providers, unsupported versions, malformed responses, oversized `sources` or `reasons` lists, and capability declarations missing id, case_id, revision or updated_at.
- [ ] 1.4 Route JSON and Arrow through the same scoped executor with host-signed cursors. With a synthetic provider and a controllable clock, test that page 2 of `time:last_24h` and of the default window uses page 1's frozen interval after the clock advances, and that changed filters, time specification, scope, read mode, tampered cursors, expired cursors and released snapshots are rejected distinctly.
- [ ] 1.5 Test latest and history semantics with a synthetic provider: latest withholds a record whose newest revision has an inaccessible source rather than returning an older revision; history omits each withheld revision from rows, totals and has-more on every page; absent, invisible and retention-expired cases return the same empty result; exact `revision:` returns one revision.
- [ ] 1.6 Verify existing fleet, graph, CNPG and warehouse query behavior and pagination remain unchanged with and without a provider.

## 2. Discovery and MCP

- [ ] 2.1 Update catalog, builder, scoped discovery, grammar and cookbook together, including history examples. Verify unsupported fields, undeclared history support and unavailable entities cannot be selected.
- [ ] 2.2 Test MCP `execute_srql` for case lookup, lists, history and recommendation evidence fields against the JSON results for the same scope. Verify the MCP tool list is identical with the provider disabled, enabled and unauthorized, and that case rights disclose no recommendations.
- [ ] 2.3 Run focused Rust and Web-NG tests, remote Bazel contracts and strict OpenSpec validation. Document activation, revocation and rollback.
