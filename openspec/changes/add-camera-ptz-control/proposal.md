# Change: Pan, tilt and zoom control for cameras

## Why

Operators can watch a PTZ camera in ServiceRadar but cannot move it. They must
open the vendor's own page, with the vendor's own password, to look somewhere
else. The recordings workspace already guesses that a camera is PTZ from its
metadata, but only to disable detection zones.

## What Changes

- **Capability.** The AXIS and UniFi Protect plugins report what a camera can do
  (pan/tilt, zoom, presets). Core stores it on the camera source and every
  surface reads that one value. The metadata guess in the workspace goes away.
- **Control session.** One operator at a time holds a short control session on a
  camera. Moves travel as small frames on the agent's existing control stream,
  not as persisted agent commands. Frames name the plugin assignment and the
  vendor camera id; they never carry an address or credential.
- **No wait for control.** The agent reads what control needs when the live page
  opens, without taking control, so the first press moves the camera at once.
- **Dead-man stop in the agent.** Movement continues only while the browser keeps
  confirming the hold. If confirmations stop for one second, the agent stops the
  camera and retries until the camera accepts the stop.
- **Presets.** Go to home and to presets that already exist on the camera.
  Creating, renaming and deleting presets is out of scope.
- **Permission.** New `devices.cameras.ptz.control`, separate from live viewing
  and grantable per device group.
- **Audit.** An append-only record of who controlled which camera, when, and how
  they moved it, including refusals.
- **UI.** On-screen stick, zoom, presets, keyboard control, and USB joysticks and
  game controllers in the camera workspace, then a compact pad on a selected `/cameras` tile.

By vendor:

| | Pan/tilt/zoom hold | Go to preset | Source |
| --- | --- | --- | --- |
| AXIS (VAPIX) | yes | yes, by name | public VAPIX docs |
| UniFi Protect | **no public API** | yes, home and numbered slots | public Protect API v7.4.99 |

## Impact

- Affected specs: new `camera-ptz-control`; `axis-camera-plugin` and
  `unifi-protect-camera-plugin` (added requirements).
- Affected code:
  - Proto: two messages on the agent control stream (`proto/monitoring.proto`).
  - Agent: `go/pkg/agent/control_stream.go`, new `camera_ptz*.go`,
    `push_loop_capabilities.go`.
  - Plugins: `go/cmd/wasm-plugins/axis`, `go/cmd/wasm-plugins/unifi-protect`.
  - Gateway: `control_stream_session.ex`.
  - Core: `Camera.Source`, `Camera.InventoryIngestor`, new PTZ session and audit
    modules, `edge/agent_command_bus.ex`, `identity/rbac/catalog.ex`,
    `identity/rbac/authorization_context.ex`, and the database check constraint
    on `device_group_grants.permissions`.
  - Web-NG: `live/camera_live/*`, a pad component and its JS hook.
- Related pending changes:
  - `add-device-group-grants` (implemented, not archived): its grant requirement
    lists the scopable keys. Phase 4 adds the PTZ key and amends that list in
    the same PR.
  - `add-camera-walls-and-dashboard-catalog`: lists PTZ as a non-goal and stays
    unchanged. Its per-site camera viewing (task 2.2) and tile work are used here
    when present, not required.
  - Branch `feat/camera-snapshots`: this change reuses its request pattern
    (assignment plus vendor camera id, capability gated). Phase 2 should start
    after it merges, to share the plugin request handling.
- Agents and plugins must be upgraded. Older ones show "Agent upgrade required"
  or no PTZ controls. Nothing existing breaks.
