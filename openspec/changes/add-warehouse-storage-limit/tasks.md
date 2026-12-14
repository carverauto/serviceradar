# Tasks

## 1. Limit

- [ ] 1.1 Measure on a test warehouse in shared-data mode how fast bucket size follows `partitions_meta` after partitions are dropped, and how far the two differ under normal load. Record the numbers in D2 and confirm or change the 90%.
- [ ] 1.2 Days that fit, as a function without side effects over sizes per dataset and day, retention settings and limit.
- [ ] 1.3 Read sizes, calculate every 15 minutes on one node, and apply `min(setting, days that fit)` through the retention applier. Lower bound, confirmation of large deletions, and missing sizes.
- [ ] 1.4 Readers that use the retention setting as the age of the oldest data use the days kept instead.

## 2. Where it comes from

- [ ] 2.1 Stored limit and the field on the data retention page, with the preview and confirmation.
- [ ] 2.2 Apply `consumers.warehouse` of the entitlement, refuse `stop_archiving`, read-only page, `warehouse_limit` capability.

## 3. Reporting

- [ ] 3.1 Figures of D5 on the page, as metrics and in the storage usage report.
- [ ] 3.2 Events.
- [ ] 3.3 Documentation of the limit and of how it works with retention days.

## 4. Proof

- [ ] 4.1 Tests: several datasets with different settings, exactly at 90%, the 7 day lower bound, a missing size, a size that is wrong once, a raised limit, no limit, an entitlement with each policy, and late data for a deleted day.
- [ ] 4.2 A test warehouse with a small limit: load 30 days, see the oldest days go, the space come back in the bucket and new telemetry still arrive.
