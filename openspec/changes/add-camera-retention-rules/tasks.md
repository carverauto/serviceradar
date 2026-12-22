# Tasks

Rules, their preview and the retention fields in SRQL are tasks of
[add-camera-recording-rules](../add-camera-recording-rules/tasks.md).

## 1. Storage needed

- [ ] 1.1 Calculate archive space and locked bytes per bucket and hours per recorder disk as specified in the [design](design.md#storage-needed).
- [ ] 1.2 Storage tab, metrics and control-plane storage status.

## 2. Documentation and proof

- [ ] 2.1 `docs/docs/camera-recording.md`.
- [ ] 2.2 Tests: storage needed at a threshold other than 90%, without a space limit, and with a limit but no overwrite policy; locked copies inside and outside the retention window; unmatched verified receipts counted once in the correct bucket.
