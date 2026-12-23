Each phase lands as its own PR through the no-mistakes gate. Source and test files
stay near 500 lines; split a module before it grows past that.

## 1. Camera lifecycle (phase 1, ships first)
- [x] 1.1 Migration: `missing_since`, `retired_at`, `retired_reason`, `retired_by` on `platform.camera_sources`; append-only `platform.camera_source_lifecycle_events` (no UPDATE/DELETE grant for the app role); backfill retiring sources whose device is soft-deleted, with event rows.
- [x] 1.2 `Camera.Source`: lifecycle attributes, `:retire`, `:mark_missing`, `:reactivate` actions that each write the event row in the same transaction; `:viewable` read (excludes retired, keeps missing with its state) used by every reader; `belongs_to :device` on `device_uid` for policy expressions.
- [x] 1.3 `Device :soft_delete` and bulk delete retire the device's sources in the same transaction, leaving `operator_removed` sources as they are; operator `:restore` reactivates only `device_deleted` sources; confirm `:gateway_restore` and the raw `on_conflict` in `inventory/sync/device_writes.ex` leave cameras retired.
- [x] 1.4 Retiring closes open relay sessions (`RelaySessionManager`) and stops recording (`ContinuousManager` and scheduled policies) for the source.
- [x] 1.5 Ingestor: keep `device_deleted` / `operator_removed` sources retired while updating observation fields; stop `lock_camera_device` failing on tombstoned devices; report descriptor failures per camera without halting the batch.
- [x] 1.6 Snapshot reconciliation: `inventory_complete` flag in the plugin result contract; UniFi Protect sets it on bootstrap snapshots; AXIS sets it per assignment; mark active sources missing (never touch `device_deleted` / `operator_removed`), retire after the grace window (camera setting, default 24 h), reactivate on reappearance.
- [x] 1.7 Readers: dashboard card (replace raw SQL in `dashboard_live/data/camera.ex` with a scoped Ash read and aggregate over the full population), `CameraMultiview`, recordings camera switcher, `CameraArchiveAccess`, relay open (`camera_retired` error), SRQL `camera_sources.rs` default filter plus `include_retired`; missing cameras listed with their state and not counted as available.
- [x] 1.8 UI: "Removed" label and retained-recordings link on retired cameras; remove-camera action and removed-cameras list with restore on `/cameras` (refused while the device is deleted).
- [x] 1.9 Tests (load `test-audit` first): device delete retires and closes sessions; restore paths; an operator removal survives device delete/restore and snapshot omission; complete vs partial snapshots; ingest of a deleted camera does not revive it and does not halt the batch; every reader excludes retired and shows missing. Unboxed tests delete what they create.
- [ ] 1.10 Verify in `demo` after rollout: query `camera_sources` for the deleted camera's row (retired, event row present) and load `/dashboard` and `/cameras` to confirm it is gone; re-check after the next UniFi Protect discovery run.
- [ ] 1.11 Tests against a synthetic recording: a retired camera's retained recording plays; once its last recording expires the retired source remains, and rediscovery keeps it retired.

## 2. Device group grants (phase 2, completes `add-device-group-grants`)
- [ ] 2.1 Implement `add-device-group-grants` as amended in this PR (many-to-many group membership, hierarchical grants, scopable camera keys, group management UI, assignment permission); tick its own `tasks.md`.
- [x] 2.2 Camera policies: `Camera.Source` reads, relay open, posters and recordings authorize on fleet-wide permission or an `exists()` over the device's memberships matching a granted group or descendant. The snapshot endpoint asks `CameraAccess` about its camera, and about that camera's recordings before it uses a recording thumbnail.
- [x] 2.3 SRQL `in:cameras` applies the actor's camera scope and supports `tags.*`, `group` (any membership, with descendants), `region`, `model` and lifecycle filters. Include any migration needed for the [dashboard discovery fields](../add-showcase-demo-portfolio/specs/dashboard-sdk/spec.md#requirement-camera-sources-are-discoverable-through-srql) from showcase task 2.4.
- [x] 2.4 Tests: scoped viewer sees only granted cameras on every surface; fleet-wide viewers unchanged; revocation applies on the next request.

## 3. Dashboard catalog (phase 3)
- [x] 3.1 `Dashboards.Folder` and `Dashboards.FolderAccessGrant` resources and migration; `folder_id` on `AuthoredDashboard` and `DashboardInstance`.
- [x] 3.2 Effective access to shared dashboards = own grants plus ancestor folder grants (recursive CTE); private dashboards stay owner/bypass only in listings, templates, search and export; reuse the instance access model from `add-dashboard-package-access-control`.
- [x] 3.3 Folder variables inherited by descendants; template flag; template resolution at a folder; preview before save.
- [x] 3.4 Hub: one level per request, breadcrumbs, move/reorder, paged search with folder paths.
- [x] 3.5 Folder subtree export/import (create-only, idempotent).
- [x] 3.6 Tests: inheritance, private dashboards not exposed by folder grants, revocation, variable precedence, template rendering, idempotent import.

## 4. Camera walls (phase 4)
- [ ] 4.1 `camera_grid` panel type in `DashboardPanel` and the definition format (query must be `in:cameras`; page sizes; pins; tour; offline handling); definition validation.
- [ ] 4.2 Camera grid component: server-side paging, tour timer, pinned-first ordering, offline tiles; split into modules under 500 lines.
- [ ] 4.3 `/cameras`: default-wall routing and the paged camera browser (search, filters, sort, bulk tag, bulk add/remove device group membership, add to wall).
- [ ] 4.4 `/dashboard` card: per-user choice of wall or query in `DashboardUserPreference`; fallbacks; counts from the authorized aggregate.
- [ ] 4.5 Reconcile `add-dashboard-sidebar-shell`'s "Camera Operations Multiview" before whichever change archives second (amended in this PR).
- [ ] 4.6 Tests: paging over a large synthetic camera set, tours, pins, preferences, card counts above 100.

## 5. Live at scale (phase 5)
- [ ] 5.1 Camera settings: per-viewer live limit (default 16), in the database, editable in settings. Written; tick when CI passes `live_budget_db_test.exs` and `recording_live_budget_db_test.exs` (they need a database).
- [ ] 5.2 `RelaySessionManager.request_open` enforces it and returns `live_budget_exhausted`; host exposes the budget. Written; tick when CI passes `live_budget_db_test.exs` and `live_budget_race_db_test.exs`.
- [x] 5.3 Client: IntersectionObserver admission, promote/demote, profile choice by tile size; replace the client constants in `dashboard_camera.js`.
- [ ] 5.4 Snapshot endpoint: relay keyframe, then recording thumbnail, then cache.
  - Built except the relay keyframe source, which stays in scope: a camera that is neither recorded nor able to return a still has no image without it. The keyframe is H.264, and the media worker that makes recording thumbnails takes only recorded blocks, so it needs a request path for one keyframe. A recording thumbnail also needs `devices.cameras.recordings.view`. Tick when that source is built and the database tests have passed in CI.
- [ ] 5.5 Edge snapshot through the agent (UniFi Protect snapshot API, VAPIX `jpg/image.cgi`), rate-limited and cached per camera.
  - Built. Tick when the database tests have passed in CI and a still has been fetched from a real UniFi Protect and AXIS camera.
- [ ] 5.6 Tests and a load check: a 64-tile page with a budget of 16 opens at most 16 sessions (checked on the server). Written; the 64-tile check is in `live_budget_db_test.exs`, so tick when CI passes it.

## 6. Dashboard SDK (phase 6; `serviceradar-sdk-dashboard` and `js/cli`)
- [ ] 6.1 Host API: `camera.resolveSet`, `camera.budget`, `camera.wall`, `camera.playback`, `camera.snapshot`; `camera.recordings.view` and `camera.snapshot.view` in the manifest allowlist and staged-import review.
- [ ] 6.2 SDK: `useCameraSet`, `<CameraWall>`, `<CameraPlayback>`, `useCameraPlayback`, `<CameraPoster>`; budget-aware, paged, virtualised `CameraGrid`; types; README.
- [ ] 6.3 Reconcile `add-showcase-demo-portfolio`'s "Camera sessions per dashboard are bounded" (amended in this PR to follow the host budget).
- [ ] 6.4 Harness mocks for sets, walls, playback, posters and budget; CLI wall templates.
- [ ] 6.5 Reference dashboard package `demo/camera-wall` mixing a wall, a grid, playback and other panels (showcase task 2.8). Validate in `demo` that two or more UniFi Protect streams play concurrently and server-side session counts return to their prior value after navigation.
- [ ] 6.6 SDK release through the trusted-publishing workflow.

## 7. Docs
- [ ] 7.1 Camera walls, catalog, templates and live budget in `docs/docs/`.
- [ ] 7.2 SDK camera guide; scoped camera access in `docs/docs/rbac-and-roles.md`.
