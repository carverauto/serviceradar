# Tasks

## 1. Limit

- [ ] 1.1 Measure on a test warehouse in shared-data mode how fast bucket size follows `partitions_meta` after partitions are dropped, and how far the two differ under normal load. Record the numbers in D2 and confirm or change the 90%.
- [ ] 1.2 Days to keep and the forecast of D1, as functions without side effects over today's date, sizes per dataset and day, retention settings, bytes that cannot be deleted for space, and limit.
- [ ] 1.3 Read sizes, calculate every 15 minutes on one node, and apply `min(setting, days to keep)` through the retention applier, with the partition count of D3. Lower bound and missing sizes.
- [ ] 1.4 Readers that use the retention setting as the age of the oldest data use the days really stored instead.

## 2. Where it comes from

- [ ] 2.1 Stored limit and the field on the data retention page, with the preview and confirmation.
- [ ] 2.2 Apply `consumers.warehouse` of the entitlement with the rules for recordings: allocation or metered `cap_bytes`, `pending` at its `effective_at`, `retention.max_days` as a cap on the settings. Refuse `stop_archiving`. Read-only page.

## 3. Reporting

- [ ] 3.1 Figures of D5 on the page and as metrics. Store one row per UTC day in the 15 minute job, and read it in the storage usage report.
- [ ] 3.2 Events.
- [ ] 3.3 Documentation of the limit and of how it works with retention days.

## 4. Proof

- [ ] 4.1 Tests: several datasets with different settings, exactly at 90%, the 7 day lower bound, days without data, a new day after everything fitted, a young warehouse below and above the limit, a forecast that deletes nothing, no growth, a missing size, a raised limit, no limit, a dataset without data, a day without a stored row, an entitlement with each policy, metered overage, a pending change and `max_days`, and late data for a deleted day.
- [ ] 4.2 A test warehouse with a small limit: load 30 days, see the oldest days go, the space come back in the bucket and new telemetry still arrive.
