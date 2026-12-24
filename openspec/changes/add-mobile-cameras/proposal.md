# Change: Cameras and camera walls in the mobile apps

## Why

Operators want to check a camera from wherever they are. The server already has
bearer-authenticated WebRTC signalling, HLS recordings and a timeline. Camera
walls and snapshot posters are being built in
`add-camera-walls-and-dashboard-catalog` (PRs #7594 and #7613). The apps should
use those, not a separate path. The server has no limit on live cameras for each
user (branch `fix/remove-live-camera-limit`), so the phone sets its own limit.

## What Changes

- Camera browser: search, filters and posters.
- Live view over WebRTC, with picture in picture. The app holds live sessions
  only for visible tiles, at most four at once; other tiles show posters.
- Camera walls: `camera_grid` panels in any dashboard, with paging and tours.
- Recording playback with the timeline.
- Server: short-lived playback tickets, because native media players do not
  reliably attach bearer headers to every HLS request. Every ticket request also
  checks the user's current camera and recording permission.

## Impact

- Affected specs: new `mobile-cameras`.
- Affected code: `mobile/`, `CameraRecordingController`,
  `CameraTimelineController`, the `mobile` scope allowlist.
- Depends on: `add-mobile-dashboards-and-observability`; phases 4 (walls) and 5
  (posters) of `add-camera-walls-and-dashboard-catalog`. The
  browser and single-camera live view do not need the walls phase.
