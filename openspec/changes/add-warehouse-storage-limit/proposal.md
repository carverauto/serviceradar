# Change: Add a space limit for the telemetry warehouse

## Why

Retention for the StarRocks warehouse is a number of days. Nothing limits how
much space those days take. When telemetry grows, the warehouse grows with it
until the storage bill or the disk is a problem.

Recordings already have a space limit. Where both use the same purchased storage,
the warehouse needs one too, so that each can have its own share.

The storage entitlement document already has a `warehouse` part with an
allocation. It is accepted and stored, but not applied. This was left as a
follow-up in `add-nvr-retention-and-timeline-playback`.

## What Changes

- An optional space limit for the warehouse. At 90% of it, the oldest days are
  deleted first, across all datasets.
- The retention days stay what the operator wants. When they do not fit, fewer
  days are kept, and the page says how many.
- The limit comes from **Settings, Data retention**, or from the storage
  entitlement on managed installations, where the page shows it read-only.
- The page, the metrics and the storage usage report show use, growth, days stored
  and days that fit. The figures are stored once per day for the report.
- Events when fewer days fit than wanted and when deletion for space starts.

Without a limit nothing changes.

## Impact

- Changed capability: `warehouse-retention`.
- Affected code: `Analytics.StarRocks.Retention`, the data retention page,
  `StorageEntitlements`, `StorageUsageReports` and its private API.
- The retention applier keeps applying the settings, capped by the entitlement's
  maximum days. For space, a job drops the oldest daily partitions by name.
