# Tasks

## 1. Rules

- [ ] 1.1 Rule resource with its checks, including the refusal of time filters and retention fields in its query, permissions, change history and settings backup.
- [ ] 1.2 Stored result on the recording policy, worked out on rule and policy changes and before each deletion pass. A failed query keeps the stored result and raises a health check.
- [ ] 1.3 Implement the wait and event for unattended rule changes in [D4](design.md#d4-a-period-that-gets-shorter-by-itself).
- [ ] 1.4 Deletion, forecasts, warnings and usage reports use the stored result.

## 2. SRQL

- [ ] 2.1 Retention fields and filters, and the device filters, on `in:cameras`. Update the query catalog and its documentation.

## 3. Settings

- [ ] 3.1 Rule list and form, with the preview and confirmation from D6 for saving, deleting, disabling and reordering.
- [ ] 3.2 Period and source on each camera's recording policy.

## 4. Storage needed

- [ ] 4.1 Calculate archive space and locked bytes per bucket and hours per recorder disk as specified in [D7](design.md#d7-storage-needed).
- [ ] 4.2 Storage tab, metrics and control-plane storage status.

## 5. Documentation and proof

- [ ] 5.1 `docs/docs/camera-recording.md`.
- [ ] 5.2 Tests: order of override, rule and default; priority; a failing query; a refused time filter; the 24-hour wait after a removed tag, a changed availability status and a deleted device; a hold; a lowered plan maximum at its effective time; the preview's amount against what the deletion job then selects, for a saved, deleted, disabled and reordered rule and for cameras an edited query no longer picks; storage needed at a threshold other than 90%, without a space limit, and with a limit but no overwrite policy; locked copies inside and outside the retention window; unmatched verified receipts counted once in the correct bucket.
