# Change: Cameras and camera walls in the mobile apps

## Why

Operators want to check a camera from wherever they are. The server already has
bearer-authenticated WebRTC signalling, HLS recordings and a timeline. Camera
walls, snapshot posters and a live session budget are being built in
`add-camera-walls-and-dashboard-catalog` (PRs #7594 and #7613). The apps should
use those, not a separate path.

## What Changes

- Camera browser: search, filters and posters.
- Live view over WebRTC, with picture in picture.
- Camera walls: `camera_grid` panels in any dashboard, with paging and tours.
- Recording playback with the timeline.
- Server: short-lived playback tickets, because native media players do not
  reliably attach bearer headers to every HLS request.

## Impact

- Affected specs: new `mobile-cameras`.
- Affected code: `mobile/`, `CameraRecordingController`,
  `CameraTimelineController`, the `mobile` scope allowlist.
- Depends on: `add-mobile-dashboards-and-observability`; phases 4 (walls) and 5
  (live budget, posters) of `add-camera-walls-and-dashboard-catalog`. The
  browser and single-camera live view do not need the walls phase.
