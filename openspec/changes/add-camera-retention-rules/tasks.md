# Tasks

## 1. Rules

- [ ] 1.1 Rule resource with its checks, including the refusal of time filters and retention fields in its query, permissions, change history and settings backup.
- [ ] 1.2 Stored result on the recording policy, worked out on rule and policy changes and before each deletion pass. A failed query keeps the stored result and raises a health check.
- [ ] 1.3 24-hour wait and event for every period that gets shorter without a person's change on the settings page.
- [ ] 1.4 Deletion, forecasts, warnings and usage reports use the stored result.

## 2. SRQL

- [ ] 2.1 Retention fields and filters, and the device filters, on `in:cameras`. Update the query catalog and its documentation.

## 3. Settings

- [ ] 3.1 Rule list and form, with the preview and confirmation from D6 for saving, deleting, disabling and reordering.
- [ ] 3.2 Period and source on each camera's recording policy.

## 4. Storage needed

- [ ] 4.1 Calculation from measured rates and stream bitrates and the overwrite threshold, and the hours each recorder disk holds.
- [ ] 4.2 Storage tab, metrics and control-plane storage status.

## 5. Documentation and proof

- [ ] 5.1 `docs/docs/camera-recording.md`.
- [ ] 5.2 Tests: order of override, rule and default; priority; a failing query; a refused time filter; the 24-hour wait after a removed tag, a changed availability status and a deleted device; a hold; a plan maximum; the preview's amount against what the deletion job then selects, for a saved, deleted, disabled and reordered rule and for cameras an edited query no longer picks; storage needed at a threshold other than 90% and without a space limit.
