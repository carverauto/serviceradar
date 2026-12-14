# Tasks

## 1. One storage

- [x] 1.1 One module that decides which destinations belong to the same storage, as SQL and for loaded rows.
- [x] 1.2 Use it in the space limit, overwriting, upload hold, forecasts, warnings, storage report and daily usage report.
- [x] 1.3 Database tests with two buckets under one reference: use, overwriting oldest first across both, upload hold; and an operator's two buckets, still counted separately.

## 2. Activation

- [x] 2.1 `PUT` and `GET /v1/media/archive-destination` with the refusals of D2.
- [x] 2.2 Tests: first activation turns upload on; a change of bucket keeps it as it was; each refusal changes nothing; replay.

## 3. Chart

- [x] 3.1 `webNg.controlPlaneRuntime.entitlements` with render checks, tests and README.

## 4. Settings page

- [x] 4.1 "Cloud storage for your recordings is being set up" in place of the entitlement wording.
- [x] 4.2 Show one storage for control-plane destinations, not buckets and generations.

## 5. Storage checks at scale (separate stage)

- [x] 5.1 Totals and hours tables, the trigger that changes them, and generated size columns on receipts. Tests for every way a recording enters or leaves storage.
- [x] 5.2 `ArchiveCapacity`, the storage report and the overwrite selection read the totals and bounded index ranges.
- [x] 5.3 `RetentionCalculator`, `RecordingHealth`, `StorageUsageReports` and `CameraRecordingPolicies` no longer load the catalog or receipts.
- [x] 5.4 Daily recount per stream, with an event for a difference, and removal of hours older than 40 days.
- [x] 5.5 Measure the upload check, settings page, metrics and overwrite selection with 50 million synthetic rows before and after. Before the change only the upload check was measured at 50 million; the other readers were measured at 5 million or 100,000. Design D4 has the numbers.

## 6. Documentation

- [x] 6.1 `docs/docs/camera-recording.md`: hosted storage, and that recordings can span buckets.
