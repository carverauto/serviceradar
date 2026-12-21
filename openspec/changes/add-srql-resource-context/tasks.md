## 1. Contract and planning

- [x] 1.1 Define versioned JSON fields, stable gap reasons, evidence provenance, time precision and bounded examples. Cover direct, peer, ambiguous and unsupported references with invented fixtures.
- [x] 1.2 Extend the existing Rust parser, plan and translation metadata. Validate shapes, aliases, quoting, duplicate tokens, limits, cursors and unsupported executors. Preserve plain queries.

## 2. Resolution and evidence

- [x] 2.1 Add a single scoped batch resolver to the JSON execution path. Authorize source and inventory before reads, handle alert event references and normalize structured identities with explicit roles.
- [x] 2.2 Implement the first virtualization adapter. Test standalone hosts, peer moves, repeated numbers across clusters, wrong type or ownership, host aliases, unassigned offline nodes, expired anchors and incomplete pages.
- [x] 2.3 Batch exact subject history, alerts and anomaly references. Test authorization per family, clock boundaries, duplicate timestamps, conflicts, truncation and timeout handling. Verify no query-per-row behavior.
- [x] 2.4a Add a scoped batch reader for originating alerts and deterministic trigger time and ID ordering. Cover null and differing devices, missing subjects, equal timestamps, limited results and denied access.
- [x] 2.4b Attach the reader's results to source_links.alerts in the scoped executor, including unresolved events. Verify the page-wide call, time and byte budgets and permission rechecks on continuation.
- [x] 2.5 Exercise isolated CNPG and StarRocks configurations. Compare normalized results under a fixed clock and assert backend selection, bounded work, cursor continuity and revocation on continuation.

## 3. Consumers and rollout

- [x] 3.1 Expose capability and compatible shapes in the SRQL catalog, builder and MCP discovery. Test query round trips and execute_srql parity under restricted permissions.
- [x] 3.2 Adopt in log, event and alert details. Test source-only fallback, exact device links, partial evidence and clear separation of current and historical observations.
- [ ] 3.3 Document the query contract, compatibility probe and rollback. Verify a synthetic cross-host case through the UI and MCP, compare query counts and latency against plain pages, and confirm no writes or duplicate client-side matching.
