# Tasks

## 1. One storage

- [ ] 1.1 One module that decides which destinations belong to the same storage, as SQL and for loaded rows.
- [ ] 1.2 Use it in the space limit, overwriting, upload hold, forecasts, warnings, storage report and daily usage report.
- [ ] 1.3 Database tests with two buckets under one reference: use, overwriting oldest first across both, upload hold; and an operator's two buckets, still counted separately.

## 2. Activation

- [ ] 2.1 `PUT` and `GET /v1/media/archive-destination` with the refusals of D2.
- [ ] 2.2 Tests: first activation turns upload on; a change of bucket keeps it as it was; each refusal changes nothing; replay.

## 3. Chart

- [ ] 3.1 `webNg.controlPlaneRuntime.entitlements` with render checks, tests and README.

## 4. Settings page

- [ ] 4.1 "Cloud storage for your recordings is being set up" in place of the entitlement wording.
- [ ] 4.2 Show one storage for control-plane destinations, not buckets and generations.

## 5. Running totals (separate stage)

- [ ] 5.1 Totals table maintained with the catalog's archive state, and a daily recount that reports differences.
- [ ] 5.2 Measure the limit check and the settings page with 50 million synthetic catalog rows before and after.

## 6. Documentation

- [ ] 6.1 `docs/docs/camera-recording.md`: hosted storage, and that recordings can span buckets.
