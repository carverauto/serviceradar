# Tasks

Each phase is one PR of about 500 lines of code plus tests. Phase 2 stores
rules without applying them. Operators cannot create rules through the
product until phase 7, so earlier phases leave recording unchanged.

Task 2.2 accepts `tags.*`, `group`, `region` and `model`. Executing these
filters depends on `feat/camera-view-scope` (task 2.3 of
`add-camera-walls-and-dashboard-catalog`). Until then, a query that SRQL
refuses leaves the result undecided. Phase 9 should follow that work.

## 1. Inputs

- [x] 1.1 Read a stream's picture size and bitrate in one place, including the keys UniFi Protect already reports, and use it in the estimates.
- [ ] 1.2 The AXIS plugin reports size and bitrate for each stream where the camera gives them.
- [x] 1.3 `cameras` in `SRQLInputResolver` for recording rules only (`camera_selection: true`; plugin inputs and plugin target policies cannot select cameras), with `in:cameras` paged by camera ID. Test a selection of several pages with a camera added and one renamed between pages.
- [x] 1.4 Projections use each recorder's reported session limit instead of a fixed 16.

## 2. Rules

- [x] 2.1 Rule resource and migration: fields of D2, unique name and order, permissions, change history.
- [x] 2.2 Query check with the allowed fields of D8, and a message for each refused kind.
- [x] 2.3 Work out a camera's result from own settings and rules (D3) and choose its stream (D2), as functions without database access.

## 3. Stored result and recorders

- [ ] 3.1 Migration: `origin`, `rule_id` and the rule's retention on `camera_recording_policies` (existing rows `own`), and the table of results per camera.
- [ ] 3.2 The job of D6, its lock, and writes only for changed cameras.
- [ ] 3.3 Recorder assignment and waiting reasons (D5), including the plan's camera and visual indexing limits.
- [ ] 3.4 Removed and restored cameras.

## 4. Unattended changes and failures

- [ ] 4.1 The 24-hour wait, its cancellation and the event (D7).
- [ ] 4.2 Failed queries keep stored results; health checks for a failing rule, for waiting cameras and for cameras of a failed or removed recorder.

## 5. Retention

- [ ] 5.1 Deletion, forecasts, warnings and usage reports use the rule's stored retention; the deletion job runs a pass first.
- [ ] 5.2 A stream that stops being recorded keeps its retention.
- [ ] 5.3 Tests carried over from the retention change: order of override, rule and default; a hold; a lowered plan maximum at its effective time; the 24-hour wait for a shorter period.

## 6. Preview

- [ ] 6.1 Differences between the current and the proposed rules, and the projection for many cameras (D9).
- [ ] 6.2 Confirmation token bound to the differences shown.
- [ ] 6.3 Tests: the amount of video shown against what the deletion job then selects, for a saved, deleted, disabled and moved rule and for cameras an edited query no longer picks.

## 7. Settings: rules

- [ ] 7.1 Rule list with order, form with the existing query builder, preview and confirmation for saving, disabling, moving and deleting.
- [ ] 7.2 "Record all cameras" when there are no rules.

## 8. Settings: cameras

- [ ] 8.1 Lists of waiting cameras and waiting changes, with "Apply now" and "Keep as it is".
- [ ] 8.2 Source ("from rule X" or "own settings") on each camera, "Use rules instead", and moving a camera to another recorder.
- [ ] 8.3 New text and "Create a rule" on the camera recording page.

## 9. SRQL

- [ ] 9.1 Fields and filters of D10, the query catalog and its documentation.

## 10. Wording

- [ ] 10.1 Replace internal wording on the Overview, Recorders, Archive, Cameras and Recording tabs (D12).
- [ ] 10.2 The same for the Retention, Health and other tabs and the camera recording page. Split from 10.1 to keep each PR reviewable; both can land at any time.

## 11. API and backup

- [ ] 11.1 Admin API with the confirmation token.
- [ ] 11.2 Rules and own settings in the settings backup.

## 12. Documentation and proof

- [ ] 12.1 `docs/docs/camera-recording.md`.
- [ ] 12.2 On a test installation: a newly discovered camera starts recording from a rule; removing its tag starts a wait and restoring it cancels the wait; a rule that picks more cameras than there are sessions lists every camera that waits. Check the policy rows and recorded blocks, not only the job's result.
