## Context

What exists and is reused:

- `AgentCommandBus.dispatch/4` writes an `agent_commands` row, binds its
  partition, marks it sent, then records the ack and the result. That suits a
  snapshot or a relay open, not a stream of moves.
- `AgentCommandBus.send_console_frame/3` already sends unpersisted frames to an
  agent over the same gRPC control stream, for interactive consoles.
- `PluginManager.runAssignmentOnDemand` runs the assignment that discovered a
  camera, with that assignment's own parameters and credential. Relay source
  resolution uses it, and `feat/camera-snapshots` does the same for stills.
  The agent pools HTTP connections across runs. A compiled module is cached only
  while a run of it is active.
- `AuthorizationContext` and `Policies.Checks.GrantedDeviceGroup` scope a
  permission key to device groups.

### Vendor facts

| Fact | Status |
| --- | --- |
| VAPIX `ptz.cgi`: `continuouspantiltmove=<-100..100>,<-100..100>`, `0,0` stops; `continuouszoommove=<-100..100>`, `0` stops | Verified [1] |
| VAPIX: `gotoserverpresetname`, `move=home`, `move=stop`, `query=presetposall`, `query=limits` | Verified [1] |
| VAPIX: `move=stop` is documented to stop pan/tilt movement; zoom stops with `continuouszoommove=0` | Verified [1]; that it interrupts preset travel is not tested on an AXIS camera |
| VAPIX success is `204`; an error is `200` with a body starting `Error:` | Verified [1] |
| VAPIX: `ptz.cgi` needs "Viewer with access to PTZ controls"; `ptzconfig.cgi` (create or remove presets) needs Administrator | Verified [1] |
| VAPIX: the `Properties.PTZ` parameter group says whether PTZ is supported; `PTZ.Support.S#` flags list abilities per channel | Verified [1] |
| VAPIX: no time limit on a continuous move is documented | Absence only [1] |
| VAPIX: an optional control queue requires cookies on every `ptz.cgi` call; guard tour and autotracking are queue groups | Verified [1] |
| UniFi Protect public API has exactly three PTZ calls: `POST /v1/cameras/{id}/ptz/goto/{slot}` (`-1` is home, `>=0` other presets, `204`), `.../ptz/patrol/start/{slot}`, `.../ptz/patrol/stop` | Verified in v7.4.99 [2] |
| UniFi Protect public API has no continuous or relative move and no preset list | Verified by the endpoint list [2] |
| UniFi Protect private API: `cameras/{id}/ptz/preset` lists presets; camera feature flags include a PTZ flag | Third-party source only [3] |
| ONVIF `ContinuousMove` takes a `Timeout` after which the camera stops by itself | Verified in the 17.12 spec [4]; not tested on an AXIS camera |

[1] https://developer.axis.com/vapix/network-video/pantiltzoom-api/
[2] https://developer.ui.com/protect/v7.4.99/post-v1camerasidptzgotoslot
[3] https://github.com/uilibs/uiprotect
[4] https://www.onvif.org/specs/srv/ptz/ONVIF-PTZ-Service-Spec-v1712.pdf

## Goals / Non-Goals

- Goals: press-and-hold that feels immediate; a camera that stops when anything
  in the path fails; clear ownership; a record of who moved what.
- Non-Goals: creating or editing presets; starting, stopping or editing patrols
  and autotracking; click-to-center; RS-485 keyboards; focus, iris, wiper;
  automated moves from alerts; Dashboard SDK control (D11); undocumented UniFi
  move calls.

## Decisions

### D1. The plugin reports the capability; core stores it once

Core validates the [camera descriptor](../../../docs/docs/wasm-plugins.md#host-abi-contract-serviceradar-sdk-go)
and stores its optional `ptz` report in the nullable
`camera_sources.ptz_capabilities` map. See `ServiceRadar.Camera.PtzCapabilities`
for validation and update semantics.

- [AXIS](../../../go/cmd/wasm-plugins/axis/README.md) probes PTZ separately
  after ordinary polling. VAPIX does not document how a missing parameter group
  affects a combined response, so identity discovery must be independent.
- [UniFi Protect](../../../go/cmd/wasm-plugins/unifi-protect/README.md) keeps
  vendor-specific model inference inside the plugin.
- Null covers both fixed cameras and cameras awaiting their first report.
  Disabling [detection zones](../../../docs/docs/vantage.md#smart-alerts-and-detection-zones)
  for null would take them from every fixed camera whose plugin never reports.
- `Recordings.ptz_camera?/1` is deleted. Its callers read the stored value.
- Preset lists are not stored in the database. They are read when a camera is
  prepared or a session opens (D12), so a renamed preset is stale here for at
  most about 10 minutes on a page that stays open.

Alternative rejected: keep guessing from `metadata`. It gives a yes or no from
the model name and cannot say that a camera has presets but no hold-to-move.

### D2. A short control session, with frames instead of commands

New control stream messages, sent only to agents that advertise `camera_ptz`:

```
core -> agent  CameraPtzRequest
  session_id, seq
  open   { plugin_assignment_id, vendor_camera_id }
  move   { hold_id, pan, tilt, zoom }        -100..100 each
  hold   { hold_id }                         confirms the current move
  stop   {}
  preset { preset_id }                       "home" or an id from opened
  close  {}
  prepare { plugin_assignment_id, vendor_camera_id }   no session, see D12

agent -> core  CameraPtzEvent
  session_id, seq
  opened  { presets: [{id, name}], capabilities }
  applied { seq }
  stopped { reason }                         released, dead_man, closed, ...
  failed  { failure_class }
  prepared { presets: [{id, name}], capabilities }     answers prepare
```

The identifiers appear only in `open` and `prepare`. The agent looks up the assignment and its
credential locally, exactly as it does for relays. No frame holds an address, a
username or a secret, and the agent never returns one.

### D3. The agent runs the plugin once per change of direction, not per key repeat

While a button is held, only `hold` frames flow. They reset a timer in the agent
and cause no plugin run and no camera request. A plugin run happens on `open`,
on a new direction or speed, on stop, and on a preset. A press and release is
two runs however long it lasts.

The open run also returns an opaque locator, such as which camera in a fleet
assignment matched. The agent keeps it in memory for the session and passes it
to later runs, so they skip the lookup. A later run may return a newer one. The
AXIS plugin uses that to carry the camera's Digest challenge from one command to
the next, which saves a round trip each time.

The runs of one press rarely overlap, so the agent holds the compiled plugin
from the first run of a session until its last stop is accepted, and while a
camera of the assignment is prepared (D12). Otherwise every command would compile
the plugin again.

Expected delay from press to the camera accepting the move. **These are
estimates, not measurements:**

| Step | Session frames (chosen) | One agent command per move |
| --- | --- | --- |
| Browser to web-ng | 10-40 ms | 10-40 ms |
| Core and gateway | 1-5 ms | 5-40 ms (two database writes before sending, more after) |
| Gateway to agent | 5-40 ms | 5-40 ms |
| Plugin start, module cached | 5-30 ms | 5-30 ms |
| Camera request; one round trip, two when the camera asks for a new digest | 10-60 ms | 10-60 ms |
| **Total** | **about 30-175 ms** | **about 35-210 ms** |

The difference per move is small. The volume is not: hold confirmations four times a second
as persisted commands would write thousands of rows an hour per operator, and a
slow database would delay a stop.

Live video delay adds to what the operator sees and is not changed here.

**Gate.** Phase 2 measures the agent part (frame received to camera response) on
a real AXIS PTZ camera. If p95 is above 150 ms, keep the frames and the session
and replace the one-run-per-change step with one long-running plugin run per
session, as the Proxmox console plugin does. That needs a new host function and
an SDK release and holds a plugin slot, so it is not built unless measured to be
needed.

Alternatives rejected:
- *Agent speaks VAPIX natively.* Fastest, but puts vendor protocol and
  authentication code in the agent for each vendor.
- *One persisted command per move.* No new messages, but see above.

Plugin slots: a stop must never wait for scheduled checks. PTZ runs use their own
allowance outside the shared limit: one run at a time per camera and at most four
sessions per agent.

### D4. Dead-man stop lives in the agent

- The browser sends `hold` every 250 ms while the control is pressed. The
  browser sends it, not the server, so a frozen tab also stops the camera.
- The agent stops the camera when 1 second passes with no accepted `move` or
  `hold`, on `stop` or `close`, when the control stream drops, and before it
  shuts down. One second tolerates three lost confirmations.
- A `hold` never starts movement. After a dead-man stop its `hold_id` is dead, so
  confirmations delayed by the network cannot restart the camera. A delayed
  `move` can run for at most one more second.
- Requests to one camera are serialized. A stop replaces any move still waiting
  and runs after one already in flight. Each run has a 2 second limit, or 10
  seconds when it must first find the camera: on open, and for a stop after an
  agent restart.
- A failed stop is retried every 500 ms, then every 5 seconds after 30 seconds,
  until the camera accepts it. The UI says "Camera may still be moving".
- Stop also interrupts travel to a preset, so a camera with presets only can be
  told to stop. AXIS sends `move=stop`, and zero zoom speed with it when the
  camera has zoom. A camera that can only zoom gets just the zero zoom speed:
  `move=stop` is documented for pan/tilt, and a refusal rejects the whole
  request.
- The one stop failure that is not retried is `ptz_unsupported`: the plugin says
  that this camera has no such stop, so asking again changes nothing. The
  operator is still told that the stop was not confirmed. A plugin reports a
  refusal by a camera with pan/tilt or zoom as another class, because that
  camera may still be moving. The marker below stays, so the next agent start
  tries once more.
- The browser also releases on pointer up, pointer cancel, window blur and page
  hide.

**What this cannot cover.** VAPIX documents no time limit on a continuous move,
so if the agent dies while the camera is moving, nothing on the network stops
it. To shorten that, the agent writes a small marker (assignment and vendor
camera id only) before the first move and removes it after an accepted stop. On
start it stops every marked camera first. systemd restarts the agent after 10
seconds, so the camera can move for roughly that long after a crash. After a
power loss, or a break between the agent and the camera, it moves until the
agent can reach it again.

Only the camera can close that gap. ONVIF `ContinuousMove` with a `Timeout`
would, but AXIS ONVIF access needs its own user on the camera. A chain of short
relative moves would also end by itself, but may be jerky. Phase 2 tries the
relative chain on hardware; see Open Questions.

### D5. One operator at a time, first come

`Camera.PtzSession` is one process per camera source, registered cluster-wide. It
holds the controller's identity, monitors their LiveView and forwards frames.

- Control is taken by the first move or preset and released after 15 seconds
  without a move, hold or preset, or when the operator leaves. Others with the permission see "In
  use by <name>" and can take it once it is free.
- There is no priority or forced takeover. With a 15 second release the wait is
  short, and a takeover rule can be added later without changing the protocol.
- The agent accepts frames only for the newest session on a camera. Opening a new
  one stops the camera and ends the old one, so a split cluster cannot leave two
  controllers active.

### D6. The camera's own patrol and autotracking are left alone

ServiceRadar never turns them on or off. A manual move is sent as it is, and
whatever the camera does afterwards follows its own settings. When the plugin can
tell that a patrol is running, the pad says so. If an AXIS camera has its control
queue enabled, v1 reports `camera_control_queue_enabled` and does not take part
in the queue, which needs cookies kept across requests.

### D7. Permission

`devices.cameras.ptz.control`, "Move cameras", default for admin and operator.

- It is scopable to device groups, with the same key list, database constraint
  and `GrantedDeviceGroup` check as camera viewing.
- Control also requires being allowed to view that camera live. Moving a camera
  you cannot see is not useful and is unsafe.
- Permission is checked on open and again on every move, hold confirmation and
  preset, from the cached authorization context, whose invalidation already covers grant and role
  changes. A revoked operator is stopped and closed.

### D8. Limits

- Browser: at most 10 direction changes a second, latest wins.
- Core: the same limit per session, and one preset per second.
- Agent: one run in flight and one waiting per camera, latest wins.
- A stop is never limited, dropped or queued behind a move.

### D9. Audit

New append-only `platform.camera_ptz_audits`, with a trigger refusing update and
delete, as `camera_recording_access_audits` has. Rows: control taken, movement
(start, end, strongest pan/tilt/zoom, stop reason), preset, control released, and
refused.

- The "control taken" row is written before the first move is sent. If it cannot
  be written, control is refused. So who had control is always known, even if a
  later movement row is lost in a crash.
- Movement rows are written after the stop and never delay one. Holds are one row
  per press, not one per frame.
- Rows are kept 90 days by default, as security events are.

### D10. Refusals

Checked in core before anything is sent, using the wording other camera surfaces
use: `camera_retired`, `camera_missing`, `ptz_unsupported`, `agent_offline`,
`agent_upgrade_required`, `in_use`, `forbidden`. From the agent or plugin:
`authentication`, `ptz_not_permitted` (the camera account may view but not move),
`camera_control_queue_enabled`, `preset_not_found`, `ptz_unsupported` (also for a
preset on a camera without presets, or without an id), and the existing connect
and timeout classes. If a camera is retired or goes missing during a session, the
session stops the camera and closes.

Credentials stay in the assignment's credential from the unified credential
model. If an AXIS inventory account lacks PTZ rights, the operator changes that
account on the camera or the stored credential. No second credential is added.

### D11. UI

- **Workspace, live view only:** a round stick for pan and tilt and a lever for
  zoom, both of which spring back; Home, preset list, who is in control. The
  speed follows how far the stick is pushed, squared, so that the first half is
  for careful aiming. There is no speed setting. A camera with presets but no
  hold-to-move shows only Home and presets. Presets are listed as soon as they
  are known, before anyone takes control. Until the session has opened, the
  status says that it is connecting. A move that ended before that is not sent,
  because nobody holds it any more; a chosen preset is sent when it opens.
- **Full screen:** the picture fills the screen and the controls lie on top of it,
  in a see-through panel in the lower left corner, without the list of keys.
- **Keyboard:** `W`, `A`, `S`, `D` to move and `Q`, `E` to zoom, by position on the
  keyboard, anywhere on the live page except in a field or while a dialog is
  open. Shift is full speed. Arrows, `+`, `-` and `H` for home need focus on the
  controls, because arrows scroll the page and move the timeline. Escape stops.
- An earlier version had eight arrow buttons and three speeds. Operators found it
  hard to aim with. The keys remain the way to move without dragging.
- **USB joysticks and game controllers:** read with the browser's Gamepad API, so
  there is nothing to install and nothing new on the server: they feed the same
  hold, permission, one-operator session and dead-man stop as the stick. AXIS
  TU9002 and TU9001 are the first target. Stick pans and tilts; twist zooms (the
  right stick or triggers on a game controller); the first buttons go to the
  first presets. The public AXIS manuals do not give the numbering of its axes and
  buttons, so the generic joystick layout applies until it is verified on a
  device. An axis counts only after it was seen in its middle, so a throttle
  resting at its end, or a stick still pushed when the operator returns to the
  window, does not move the camera. RS-485 keyboards (Pelco-D/P) are out of scope.
- **Tiles:** a compact pad on the selected live tile on `/cameras`. Never on
  posters or several tiles at once.
- **Without permission:** the workspace shows the pad disabled with the reason,
  as device controls outside a grant do. Tiles show nothing.
- **Dashboard SDK: deferred.** Packages would need their own capability and
  review, since a package could move cameras under the viewer's name. A camera
  rendered inside a package shows no pad. A later change can add
  `camera.ptz.control` over the same session.

### D12. The camera is prepared when its page opens

Opening a session took about 1.7 seconds on a real AXIS camera with a round trip
of 112 ms, against about 0.17 seconds for a move. The agent compiles the plugin,
connects, and makes several requests one after another: login challenge, identity,
PTZ abilities, preset list. None of them moves the camera, so they need not wait
for the operator.

- A connected live page whose viewer may move the camera asks for `prepare`, and
  again every 15 seconds with its access check. Core checks the same permission
  and camera state as for an open. It writes no audit row, because nobody takes
  control and nothing moves.
- The agent runs the plugin's `open`, and keeps the compiled plugin, the locator,
  the abilities and the presets in memory. Everyone who asks meanwhile gets that
  one answer. It is not a session: it is not counted as one, ends none and holds
  up no command.
- An open of a prepared camera is answered from memory. An open that arrives
  during the read waits for that read instead of starting another.
- What is kept belongs to the assignment as it was: plugin, parameters,
  credential and permissions. After any change it is not used.
- The first command proves what was kept. If the camera does not accept it, the
  agent drops what it kept, finds the camera and confirms its identity again, and
  then sends the command if the operator still holds it. A preset that no longer
  exists is reported at once, and the list is read again. A stop that fails is
  retried with a new lookup.
- An address can pass to another camera while a page is open. The AXIS plugin
  therefore answers a login only for the Digest realm the locator was made with,
  which carries the serial number. A camera without Digest gives no such sign,
  which is one reason for the age limits below.

Limits per agent:

| Limit | Value |
| --- | --- |
| Prepared cameras | 16; one whose page has not asked for 45 seconds makes room for another |
| Reads at once | 4; others wait their turn |
| Kept after the last page asked | 3 minutes |
| Read again while a page stays open | after 10 minutes, in the background; never used after 15 |
| Repeat after a failed read | 1 minute, so that a wrong password does not lock the account |

Prepare is sent only when the agent advertises `camera_ptz_prepare` and its
gateway session says that it forwards the frame. An older gateway could not encode
it. Otherwise, and when a prepare fails, the page shows nothing and control opens
as before.

The camera may still close an idle connection or expire the Digest nonce. The
first move then costs a new connection or a second request. Keeping both alive
would mean steady traffic to every camera on screen.

Alternatives rejected:
- *Open a real session when the page loads.* It takes control from others.
- *Store presets in the database.* The wait for the locator would remain, and a
  copy would have to be kept in step.
- *Send the plugin's requests in parallel.* It shortens the wait and does not
  remove it, and the plugin has no concurrent HTTP calls.

## Risks / Trade-offs

- A prepared camera keeps its compiled plugin in the agent's memory for as long as
  a page shows the camera, and three minutes longer. Cameras of one assignment
  share it.

- Frames share the control stream with config pushes, so a large push can delay
  one. A delayed stop is covered by the 1 second dead-man in the agent.
- Moving a camera changes what is being recorded. The audit row explains why; no
  timeline marker is added in this change.
- UniFi Protect users will expect a direction pad. The UI states that the vendor
  offers presets only.

## Migration Plan

Additive: one nullable column, one table, one permission key, a widened check
constraint, two proto messages. Ship agents and plugins first or last; the
capability gate handles either order. Rollback hides the controls; agents that
receive no frames do nothing.

## Open Questions

1. **How strict must the stop be when the agent itself dies?** Recommended:
   accept the restart-and-stop behaviour in D4 (about 10 seconds after a crash)
   unless the phase 2 hardware test shows short relative moves are smooth, in
   which case use them for AXIS because the camera then stops by itself.
   Requiring ONVIF would mean a second camera account per AXIS camera.
2. **Who gets the permission by default?** Recommended: admin and operator.
3. **Should a supervisor be able to take control from someone?** Recommended: not
   in v1; control frees itself after 15 seconds without a move.
4. **UniFi Protect: presets only?** Recommended: yes. The public API has no move
   call, and undocumented calls can break with any controller update.
5. **Should operators create presets here?** Recommended: no. On AXIS it needs an
   administrator account on the camera, and UniFi has no public call for it.
6. **Should ServiceRadar pause a patrol when an operator takes control?**
   Recommended: not in v1. Changing it risks leaving a patrol switched off. UniFi
   has public start and stop calls if this is wanted later.
7. **May the Dashboard SDK move cameras?** Recommended: defer.
