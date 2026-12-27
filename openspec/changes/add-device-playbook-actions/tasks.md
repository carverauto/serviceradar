## 1. Review and discovery
- [ ] Inventory existing RBAC, provisioning, approval and operation contracts. Define trusted content sources and verify immutable evidence.
- [ ] Implement one review across inventories, atomic persistence with Ash, revocation, audit and scoped approval requests. Preserve previous expiry semantics.
## 2. Device actions
- [ ] Wire row and multi-select actions to server-authorized preview, check and run. Cover filters, cross-page selection, exact target confirmation and no silent exclusions.
- [ ] Revalidate permissions, evidence, membership, identity, holds and overlap at dispatch. Preserve schedule controls and stop after uncertain changes.
## 3. Progress and verification
- [ ] Project bounded, redacted AWX events into operation detail and CLI follow. Test spoofed, duplicate, missing, delayed and suppressed events.
- [ ] Test RBAC denials and changes, mixed inventory, stale previews, replay, concurrency, recovery and rollback with database and browser tests.
- [ ] Validate on disposable Debian and RPM hosts with a non-admin operator. Document the zero-input workflow, blockers and recovery.
