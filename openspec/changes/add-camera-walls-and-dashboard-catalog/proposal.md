# Change: Camera walls, a dashboard catalog, and a camera lifecycle that honors deletion

## Why

Three problems with how cameras are viewed today, all visible on the demo:

1. **A deleted camera stays on screen.** Deleting a camera's device sets
   `ocsf_devices.deleted_at` and nothing else. `platform.camera_sources` has no
   lifecycle column and no foreign key to the device, and no camera reader
   checks the device tombstone: the `/dashboard` Camera Operations card (raw
   SQL in `dashboard_live/data/camera.ex`), the `/cameras` wall
   (`CameraMultiview.load_relay_candidates_from_db`), the recordings camera
   switcher, `RelaySessionManager.request_open`, and SRQL `in:cameras`. The
   ingestor also never retires a source when the vendor stops reporting it, so
   a camera removed from UniFi Protect keeps its last `availability_status`
   (`available`) indefinitely and keeps counting as online.
2. **Users cannot choose what they look at.** The Camera Operations card and
   the `/cameras` wall show the first N camera sources by creation time. There
   is no selection, ordering, search, saved view or per-user preference. The
   wall stops at 32 tiles and 96 candidates; the card's totals are computed
   from the first 100 rows and bypass authorization scope.
3. **Nothing scales to a real camera estate.** An operator with thousands of
   cameras across many sites (for example an airport operator organised by
   region, airport, terminal and gate) needs many camera dashboards organised
   the way their business is, not one wall. Dashboards today live in a flat
   hub list with no folders, and dashboard SDK packages can show at most nine
   live tiles, capped only in the browser, with no recordings, snapshots or
   camera sets.

## What Changes

- **Camera lifecycle (bug fix, ships first).**
  - Camera sources gain a lifecycle: active, missing (vendor stopped reporting
    it), retired (device deleted, vendor removal confirmed, or removed by an
    operator). Every change is recorded in an append-only lifecycle audit.
  - Device soft delete retires the device's camera sources in the same
    transaction, closes their relay sessions and stops their recording
    schedules. Recorded video is kept until its retention ends.
  - A complete vendor inventory snapshot that omits a known camera marks it
    missing; after a grace window it is retired with reason `vendor_removed`.
  - Every camera reader excludes retired sources by default; relay open refuses
    them with a distinguishable error; missing cameras stay listed with their
    state and do not count as available, on every surface including the SDK;
    recordings of a retired camera stay reachable and are labelled "Removed".
    Retired sources are kept, so a removed camera cannot be recreated by
    ingest, and an operator removal survives device delete and restore.
  - Ingest never revives a camera whose device an operator deleted, and one
    bad descriptor no longer halts the rest of the batch.
  - Operators can remove a camera directly from `/cameras`.
- **Dashboard catalog.** A hierarchical folder tree for every dashboard kind
  (authored dashboards and dashboard package instances), with access grants
  inherited down the tree for shared dashboards (private dashboards stay
  private), search across the whole catalog, and folder
  variables inherited by descendants. A dashboard marked as a folder template
  is offered at every descendant folder and renders with that folder's
  variables, so one "gate wall" definition serves hundreds of gates.
- **Camera walls.** A camera wall is an authored dashboard with one or more
  `camera_grid` panels whose camera selection is an `in:cameras` SRQL query plus
  an optional pinned order. Walls page through any number of cameras, rotate as
  tours, and import and export through the portable definition format, so a
  large estate can generate its walls as code.
- **Camera selection everywhere.** `/cameras` becomes a camera browser (search,
  filter, paged across the whole estate, bulk tagging, open in wall) plus the
  user's default wall. The `/dashboard` Camera Operations card shows the wall
  or camera query the user picks, and its counts cover the user's whole
  authorized camera population.
- **Live at scale.** A server-issued live budget per viewer replaces the
  client-side constants. Only visible tiles hold live sessions; tiles over
  budget show snapshot posters; tile size picks the stream profile.
- **Dashboard SDK.** Packages can resolve camera sets (by query or wall)
  with paging, render a saved wall, play recordings and timelines,
  show snapshot posters through new host capabilities, and read the server's
  live budget instead of a constant of nine. The dev harness mocks all of it.
- **Per-site camera access.** Completes `add-device-group-grants`, amended
  here: a device can belong to any number of device groups, grants cover
  descendant device groups, can scope
  `devices.cameras.view` and `devices.cameras.recordings.view`, and come with
  the device group management UI they lacked. A gate's security team sees only
  its gate's cameras on every surface.
- `in:cameras` gains device attributes (tags, group with descendants, region,
  model), lifecycle filters and the viewer's camera scope, so walls and
  recording rules select cameras the same way.
- **Showcase camera work folded in.** Takes over `add-showcase-demo-portfolio`
  tasks 2.4 (authorization-filtered SRQL camera entity) and 2.8 (reference
  camera dashboard validated in `demo`), and amends its fixed nine-session cap
  to follow the server's live budget. Its detector and detection-overlay work
  (4.x) stays there.

## Impact

- Affected specs: `device-inventory` (camera lifecycle), new `dashboard-catalog`,
  new `camera-walls`, `dashboard-sdk`. This PR also amends the pending deltas
  of `add-device-group-grants` (`device-group-grants`, `ash-authorization`),
  `add-showcase-demo-portfolio` (`dashboard-sdk`) and
  `add-dashboard-sidebar-shell` (`build-web-ui`).
- Affected code:
  - Core: `Camera.Source` and a new lifecycle audit, `Inventory.Device`
    soft delete / restore, `Camera.InventoryIngestor`, `RelaySessionManager`,
    `ContinuousManager`, camera settings for live budgets, dashboard folder and
    grant resources, `AuthoredDashboard` / `DashboardPanel` (new panel type).
  - SRQL: `rust/srql/src/query/camera_sources.rs`.
  - Web-NG: `camera_live/*`, `camera_multiview.ex`, `dashboard_live/data/camera.ex`
    and `camera_panel.ex`, `dashboard_hub_live`, authored dashboard rendering,
    `assets/js/lib/camera_relay/dashboard_camera.js`, `DashboardWasmHost.js`.
  - Edge: a rate-limited snapshot request through the agent for cameras
    without a live session or recent recording (UniFi Protect and AXIS plugins).
  - SDK repo `carverauto/serviceradar-sdk-dashboard`: `src/camera.*`, new
    camera-set, wall, recording and snapshot helpers, harness mocks, README.
  - CLI `js/cli`: harness camera mock and definition templates for walls.
- Related pending changes:
  - `add-device-group-grants`: amended in this PR and implemented as phase 2.
  - `add-showcase-demo-portfolio`: tasks 2.4 and 2.8 move here; its
    "Camera sessions per dashboard are bounded" requirement is amended in this
    PR to follow the server-issued live budget.
  - `add-dashboard-sidebar-shell`: its "Camera Operations Multiview"
    requirement is amended in this PR so the default view is the user's wall.
  - `add-dashboard-package-access-control`: package instances placed in folders
    use its instance access model; folder grants extend access to shared
    instances only (private stays private), not a second model.
  - `add-camera-recording-rules`: its rules use the `in:cameras`
    device-attribute filters added here.
- Not breaking: existing authored dashboards, packages and the nine-tile SDK
  camera API keep working; the SDK constant becomes the default when a host
  does not issue a budget.
