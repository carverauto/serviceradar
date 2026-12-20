## 1. Contract and planning

- [x] 1.1 Define versioned JSON fields, stable gap reasons, evidence provenance, time precision and bounded examples. Cover direct, peer, ambiguous and unsupported references with invented fixtures.
- [x] 1.2 Extend the existing Rust parser, plan and translation metadata. Validate shapes, aliases, quoting, duplicate tokens, limits, cursors and unsupported executors. Preserve plain queries.

## 2. Resolution and evidence

- [ ] 2.1 Add a single scoped batch resolver to the JSON execution path. Authorize source and inventory before reads, handle alert event references and normalize structured identities with explicit roles.
- [ ] 2.2 Implement the first virtualization adapter. Test standalone hosts, peer moves, repeated numbers across clusters, wrong type or ownership, host aliases, unassigned offline nodes, expired anchors and incomplete pages.
- [ ] 2.3 Batch exact subject history, alerts and anomaly references. Test authorization per family, clock boundaries, duplicate timestamps, conflicts, truncation and timeout handling. Verify no query-per-row behavior.
- [ ] 2.4 Extend the alert reader's event ID filter to a bounded set and fetch originating alert source links once per page under event and alert access. Test a null-device originating alert, a differing device, an unresolved subject, a same-timestamp alert and a denied family.
- [ ] 2.5 Exercise isolated CNPG and StarRocks configurations. Compare normalized results under a fixed clock and assert backend selection, bounded work, cursor continuity and revocation on continuation.

## 3. Consumers and rollout

- [ ] 3.1 Expose capability and compatible shapes in the SRQL catalog, builder and MCP discovery. Test query round trips and execute_srql parity under restricted permissions.
- [ ] 3.2 Adopt in log, event and alert details. Test source-only fallback, exact device links, partial evidence and clear separation of current and historical observations.
- [ ] 3.3 Document the query contract, compatibility probe and rollback. Verify a synthetic cross-host case through the UI and MCP, compare query counts and latency against plain pages, and confirm no writes or duplicate client-side matching.
