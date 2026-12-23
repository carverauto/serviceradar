## Context

Cameras reach ServiceRadar as plugin results (UniFi Protect sends a full
bootstrap snapshot each run; AXIS reports per assignment) and are upserted by
`Camera.InventoryIngestor` into `platform.camera_sources`, keyed by
`(vendor, vendor_camera_id)`, with `device_uid` as plain text. Live viewing goes
through `RelaySessionManager`, which shares one upstream relay per camera and
profile across viewers. Recording is keyed by `camera_source_id`; several
recording tables restrict deletion of the source, so a camera with footage can
never be hard-deleted while that footage exists.

The views that show cameras pick "the first N by `inserted_at`" and have no
saved state. Authored dashboards already have a portable definition format,
variables, panels, per-user favorites/defaults and user/group grants; package
instances have their own access model under `add-dashboard-package-access-control`.

## Goals / Non-Goals

- Goals:
  - A deleted or vanished camera disappears from every live view and cannot be
    streamed, while its recordings stay reachable until retention ends.
  - Users choose and save what they watch; organisations build a catalog of
    camera dashboards shaped like their business.
  - Views work for estates of 10,000 cameras: nothing loads the full camera
    list into a page, and live session count is bounded by the server.
  - SDK packages get the same camera building blocks as first-party pages.
- Non-Goals:
  - Per-camera grants; the unit of scoped access is the device group.
  - Scoping device inventory reads; only camera viewing is scoped (D7).
  - Video analytics, PTZ control, audio, or new recording features.
  - Untrusted (sandboxed) dashboard packages; browser modules stay trusted.

## Decisions

### D1. Camera lifecycle lives on the source, not only on the device

Add to `camera_sources`: `missing_since`, `retired_at`, `retired_reason`
(`device_deleted | vendor_removed | operator_removed`) and `retired_by`.
Derived state: retired if `retired_at` is set, missing if `missing_since` is
set, active otherwise. Every transition writes a row to an append-only
`platform.camera_source_lifecycle_events` table (no update or delete grants,
no bypass flag), so a retire that is later undone leaves a trace.

- Why on the source: recordings, holds and policies are keyed by the source and
  outlive the device. Readers can filter one table without a join, and a camera
  can be retired while its device lives on (an NVR that stops exposing it).
- Alternative rejected: join every reader to `ocsf_devices.deleted_at`. It
  misses vendor removal and operator removal, and every new reader must
  remember the join (the current bug is exactly a forgotten filter).
- Alternative rejected: hard-delete the source. Recording foreign keys refuse
  it, and it would destroy access to retained footage.

Retired sources are kept indefinitely, even after their last recording
expires: the retained `(vendor, vendor_camera_id)` row with its retirement is
what keeps ingest from recreating a removed camera.

### D2. Close the creating path before filtering readers

Writers, in order of implementation:
1. `Device :soft_delete` and bulk delete retire the device's sources in the
   same transaction, except sources already retired as `operator_removed`,
   which keep that reason. `Device :restore` (operator action) reactivates
   only sources whose `retired_reason` is `device_deleted`, so an operator
   removal survives a device delete and restore. `:gateway_restore` and the
   raw `on_conflict` in `inventory/sync/device_writes.ex` do not reactivate
   cameras. Restoring a removed camera is refused while its device is
   deleted.
2. The ingestor: a descriptor for a retired source with reason
   `device_deleted` or `operator_removed` updates observation fields only
   (`last_activity_at`, a `still_reported` marker) and stays retired. It no
   longer fails on a tombstoned device (`lock_camera_device` reading `:read`),
   and a failing descriptor is reported per camera instead of halting the
   batch.
3. Snapshot reconciliation: only a payload the plugin declares complete for
   its assignment (`inventory_complete: true`) can mark active sources of that
   assignment missing; omission never touches a source already retired as
   `device_deleted` or `operator_removed`. A source missing longer than the grace window (default
   24 hours, a camera setting) is retired as `vendor_removed`. A source
   reported again before then clears `missing_since`; a `vendor_removed`
   source reported again is reactivated.

Readers then apply one default rule on every surface (first-party walls, the
browser, the dashboard card, SRQL and the SDK camera APIs): exclude retired
sources, include missing sources with a visible missing state that does not
count as available. It is implemented once, as a shared Ash read
(`Camera.Source :viewable`) and SRQL's default filter; the raw SQL in the
dashboard summary is replaced by a scoped Ash aggregate.

### D3. One catalog for every dashboard kind

New resources `Dashboards.Folder` (`parent_id`, `name`, `slug`, `position`,
`variables`, `owner`, `visibility`) and `Dashboards.FolderAccessGrant`
(user or group, `:view | :edit`). `AuthoredDashboard` and `DashboardInstance`
gain an optional `folder_id`. Effective access to a shared dashboard is the
union of its own grants and those of its ancestor folders. A private dashboard
stays private (owner and administrative bypass only) whatever its folder;
folder grants never extend it, in listings, template listings, search or
subtree export. Visibility can only narrow inside a folder the viewer cannot
see. Depth is unbounded; the hub loads one
folder level at a time plus search results, never the whole tree.

- Alternative rejected: camera-only folders. Customers mix cameras with other
  panels, and SDK packages must be organised the same way.
- Alternative rejected: reuse `Inventory.DeviceGroup`. It groups devices, not
  dashboards, and has no UI.

### D4. Folder variables and folder templates

A folder's `variables` map is inherited by descendants; nearer folders win.
A dashboard renders with its own variables overlaid by its folder chain.
A dashboard flagged `folder_template` is listed at every descendant folder and,
opened there, renders with that folder's resolved variables. Example: folder
`ORD` sets `site` to the ORD device group, child `T1` sets `site` to the T1
group, and a template wall at the root queries `in:cameras group:$site`.

This is how 8,000 cameras become manageable without hand-picking: add
cameras to device groups (bulk, CSV), build the folder tree, define a few
templates. A device can belong to any number of groups, so groups can model
location, function (entrance cameras) and team at once. Tags remain available
for ad-hoc selection, but access never reads tags because anyone who can edit
a device can edit its tags. Definitions and folder trees import and export, so
the tree can be generated from a customer's site list.

### D5. A camera wall is an authored dashboard with `camera_grid` panels

Add `camera_grid` to `DashboardPanel` visual types. Its query must target
`in:cameras`; its options: tiles per page (1, 2, 4, 8, 9, 16, 25, 32, 36, 49, 64; a superset of today's 2-32 presets),
pinned camera ids shown first in order, tour interval, quality policy, and
whether offline cameras occupy tiles. Paging is server-side (SRQL limit/offset
or cursor), so a wall over 8,000 cameras loads one page.

- Why authored dashboards: they already have persistence, grants, favorites,
  default dashboard, variables, the portable definition and import/export.
  A wall can also carry stat or table panels next to its grids.
- `/cameras` hosts the full-screen wall viewer for the user's default wall and
  a camera browser. The `/dashboard` card stores a per-user choice of wall or
  camera query in `DashboardUserPreference`.

### D6. Every tile on screen plays; posters for everything else

- There is no limit on live cameras per viewer, page or dashboard. Viewers of one
  camera at one quality share one relay, so the camera is pulled once however
  many people watch, and another viewer costs one more WebRTC sink on the core
  pod that ingests that camera.
- An earlier version of this design had a per-viewer limit (default 16, enforced
  by the server). It was removed: no measurement supported the number, it counted
  cameras that were already streaming to others, and a shared control-room login
  hit it across its screens. Capacity comes from more core pods for more cameras
  and more web-ng pods for more pages.
- The browser holds live sessions only for tiles in the viewport
  (IntersectionObserver) and releases them after the existing hidden-tab grace.
  Tiles off screen or on later tour pages show posters.
- Tile size chooses the profile: the lowest relay-eligible profile above the
  tile's pixel size.
- Posters (`GET /api/cameras/:id/snapshot`) come from, in order: the latest
  keyframe of an active relay session, a recording thumbnail within the
  freshness window, or an edge snapshot request through the agent (UniFi
  Protect snapshot API, VAPIX `jpg/image.cgi`), cached and rate-limited per
  camera. The edge request is the only new edge work and lands last.

### D7. Per-site camera access through device group grants

`add-device-group-grants` already links a user group to a device group with a
list of permission keys and adds a widening `authorize_if` branch. This change
completes it and extends it in three ways, amended in that change's own files:

- **Many-to-many membership.** `platform.device_group_memberships` replaces
  `Device.group_id`, so a device (and its cameras) can belong to any number of
  groups; a migration carries existing `group_id` values into memberships.
- **Hierarchy.** A grant on a device group covers its descendants, resolved
  into the cached granted group ids (per permission key) when the actor
  context loads.
- **Scopable keys.** Grants may carry `devices.update`,
  `devices.cameras.view` and `devices.cameras.recordings.view`. Camera
  policies authorize on the fleet-wide key or an Ash `exists()` filter: some
  membership of the camera's device names a group in
  `^actor(:granted_device_group_ids_for, key)`. It composes for reads and bulk
  actions. Camera viewing is the one scoped read; device inventory reads stay
  fleet-wide.
- **Group management.** Device groups get a settings UI (tree, create, move,
  delete) and membership add/remove from the device list, the camera browser
  and CSV import. The existing `Device :assign_to_group` action evolves into
  membership add/remove under its own non-scopable `devices.groups.assign`
  permission, separate from general update, so a scoped user cannot change
  memberships to widen their own scope.

Device groups are where cameras are (and who may see them); dashboard folders
are how dashboards are organised. They stay separate concepts.

### D8. SDK uses host capabilities, never raw endpoints

New capabilities in the manifest allowlist: `camera.recordings.view` and
`camera.snapshot.view`. `camera.stream.view` keeps its meaning. The host adds
`api.camera.resolveSet({query | wall_id, page})`,
`api.camera.snapshot(el, id)`, `api.camera.playback(el, id, range)`, and
`api.camera.wall(el, wall_id)`. Each reuses the web-ng player hooks and is
authorized server-side with the viewer's permissions. SDK `CameraGrid` pages
and virtualises, and has no cap of its own.

## Risks / Trade-offs

- Retiring on vendor omission could hide a camera during a flapping NVR ->
  only complete snapshots count, a 24-hour grace, reactivation on reappearance,
  and every transition is audited.
- Folder grant inheritance adds an authorization join on hub listing -> one
  recursive CTE over folders per request; folder counts are small relative to
  cameras.
- Edge snapshots add camera load -> rate limit per camera, cache, and prefer
  relay keyframes and recording thumbnails.
- Template walls make a bad query affect many folders -> preview the cameras a
  template resolves to at a chosen folder before save.

## Migration Plan

1. Migration adds lifecycle columns and the audit table. A one-time backfill
   retires sources whose device is soft-deleted (`device_deleted`), with audit
   rows.
2. Ship lifecycle writers, then readers (phase 1, independent PR).
3. Device group grants with camera scope (phase 2).
4. Dashboard catalog (phase 3).
5. `camera_grid`, `/cameras` browser, card preference (phase 4).
6. On-screen admission, posters, edge snapshot (phase 5).
7. SDK and harness (phase 6, SDK repo plus `js/cli`).

Rollback: reverting the lifecycle filter exposes retired cameras again. The
lifecycle columns, folders and panel types are additive. Phase 2 replaces
`Device.group_id`. A rollback to that column cannot preserve multiple
memberships per device.

## Open Questions

- Should a `vendor_removed` camera that reappears with the same vendor id after
  months be reactivated or created as new? Proposed: reactivate, audited.
- Default per-viewer live limit: 16 proposed; confirm against relay capacity
  numbers from `add-scalable-camera-recording-plane`.
