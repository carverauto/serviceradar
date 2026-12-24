Each phase is one PR of about 500 lines of code plus tests, through the
no-mistakes gate. Load `test-audit` before writing tests. Fixtures are invented.

## 1. Capability
- [x] 1.1 AXIS: report `ptz` in the camera descriptor from `Properties.PTZ` and `PTZ.Support`; digital-only PTZ is not reported.
- [x] 1.2a UniFi Protect: report `ptz` with presets only, from the bootstrap flag `featureFlags.isPtz`, else the model name.
- [ ] 1.2b **Open:** confirm `featureFlags.isPtz` on a controller with a PTZ camera. The name comes from the uiprotect source and its sample bootstrap, where one fixed device has it as `false`; no sample shows `true`, and Ubiquiti does not document it. The public API (v7.4.99) has no PTZ flag, so an API-key assignment depends on the model name in `type`.
- [x] 1.3 Migration and ingest: nullable `camera_sources.ptz_capabilities`, validated; an unknown or malformed value is dropped without failing the camera.
- [x] 1.4 Replace `Recordings.ptz_camera?/1` and its callers with the stored value.
- [x] 1.5 Tests: PTZ, fixed, zoom-only and malformed descriptors; detection zones stay disabled for a PTZ camera.

## 2. AXIS control and the latency gate
- [x] 2.1 Request and result documents `serviceradar.camera_ptz_request.v1` and `serviceradar.camera_ptz.v1`, passed as a host-owned config key as snapshots do.
- [x] 2.2 AXIS plugin: open (locate, list presets), move, stop, preset, home; map a `200` body starting `Error:` to a failure class.
- [x] 2.3 Agent: run one PTZ request against an assignment, outside the shared plugin limit.
- [ ] 2.4 Measure p50 and p95 on an AXIS PTZ camera, for one camera and for a fleet assignment. Record the result in design D3 and decide the gate (p95 of 150 ms).
- [ ] 2.5 On the same camera, check: pan/tilt and zoom in one request; the control-queue error; a manual move during a guard tour; whether renewed relative moves are smooth. Update design D4 and D6.
- [x] 2.6 Tests: each request against a synthetic VAPIX server, including digest auth and error bodies.

## 3. Agent control session
- [x] 3.1 Proto: `CameraPtzRequest` and `CameraPtzEvent` on the control stream; advertise `camera_ptz`.
- [x] 3.2 Session manager: one session per camera, newest wins, four per agent, serialized runs, latest move wins, stop first.
- [x] 3.3 Dead-man: 1 second lease, stop on stream loss and shutdown, retries, dead `hold_id`.
- [x] 3.4 In-motion marker file, and stop marked cameras on start before other work.
- [x] 3.5 Tests with a controlled clock: lost holds, late holds, stop during a slow move, failed stop retried, restart with a marker, full plugin limit does not block a stop.

## 4. Core session, permission and audit
- [x] 4.1 `devices.cameras.ptz.control` in the catalog; add it to the scopable keys and widen the `device_group_grants` check constraint; amend the key list in `add-device-group-grants` in the same PR.
- [x] 4.2 Gateway: forward PTZ frames both ways, bound to the authenticated agent.
- [x] 4.3 `Camera.PtzSession`: one per camera cluster-wide, first come, 15 second release, owner monitor, limits, refusals, permission check on every move and hold.
- [x] 4.4 `platform.camera_ptz_audits`, append-only, with retention.
- [x] 4.5 Close sessions when a camera is retired or marked missing.
- [x] 4.6 Tests: scoped and unscoped operators, revoked mid-hold, two operators, owner crash, refusal per class, audit row before the first move. Unboxed tests delete what they create.

If phase 4 exceeds the size limit, split 4.1 and 4.4 into their own PR.

## 5. Workspace UI
- [x] 5.1 Stick, zoom lever, Home, presets and controller name in the live workspace; disabled state with the reason.
- [x] 5.2 JS hook: stick, lever and keyboard holds, 250 ms confirmations, release on blur, hide and cancel.
- [x] 5.3 Tests: hook unit tests; LiveView tests for capability, permission and in-use states.
- [x] 5.5 USB joysticks and game controllers through the Gamepad API, with tests.
- [ ] 5.6 Verify an AXIS TU9002 and TU9001: axis and button numbering, both toggle states.
- [ ] 5.4 Verify in `demo` on the AXIS camera: hold, release, close the tab mid-hold, stop the agent mid-hold. Confirm on video that the camera stops, and read the audit rows.

- [x] 5.7 Prepare the camera when its page opens (design D12): frame, agent state with its limits, permission check, presets listed before control, fallback when what was kept is wrong, older agents and gateways.
- [ ] 5.8 Measure on the AXIS camera from 5.4: press to first movement with a prepared camera, also after the page was idle for several minutes.

## 6. UniFi Protect presets
- [ ] 6.1 Plugin: home and numbered slots through the public API; names from the private preset list only when it answers.
- [ ] 6.2 Show the running patrol when the controller reports one.
- [ ] 6.3 Tests against a synthetic controller: no API key, unknown slot, non-PTZ camera.

## 7. Tiles and docs
- [ ] 7.1 Compact pad on the selected live tile on `/cameras`, using the phase 5 hook.
- [ ] 7.2 `docs/docs/`: who can move cameras, AXIS account rights, vendor differences, what happens when a connection drops; the new key in `docs/docs/rbac-and-roles.md`.
