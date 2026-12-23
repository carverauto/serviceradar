Phases 1 to 3 are one PR each, about 500 lines including tests, through the
no-mistakes gate. Load `test-audit` before writing tests. Phases 5 to 7 are not
approved by this change; each gets its own proposal.

## 0. Hardware check on the loan unit (no code)

Notes stay out of the repository. Fixtures are invented from the shape learned
here, never copied: no serial, address, name, position or captured payload.

- [ ] 0.1 Record model, AXIS OS version, account role, and which ports are open from the agent.
- [ ] 0.2 Record the `ProdType` value, the radar entries in API discovery, and `Properties.Radar` and `ImageSource` from `param.cgi`, with the role each call needs.
- [ ] 0.3 Run the current plugin unchanged: result status, device, stream profiles, still image.
- [ ] 0.4 Open the live view on `/cameras`: codec, resolution, frame rate, time to first picture, reference map. Try the built-in speed overlay if offered.
- [ ] 0.5 Set one area scenario. Over WebSocket and MQTT, record topic spelling, accepted filter prefixes, whether `source` is present, `active` values, whether the scenario name appears, and how many topics one alarm produces.
- [ ] 0.6 Use `sendAlarmEvent` (Operator) to test without anyone moving. Record alarm-to-table delay on MQTT.
- [ ] 0.7 In road monitoring, repeat 0.5 and record lanes and whether people are reported. Restore the original profile, with the lender's agreement.
- [ ] 0.8 Watch the RTSP metadata track for 10 minutes: frames and bytes per second, objects at once, fields present, position with and without location set.
- [ ] 0.9 Update the assumed facts in `design.md` by class, without device data.

## 1. A radar is shown as a radar (PR 1)

- [ ] 1.1 Plugin: detect the kind (design D2) for single and fleet polling, within the existing time budget; send `sensor_kind`.
- [ ] 1.2 Core: nullable `camera_sources.sensor_kind`, migration, ingest rules.
- [ ] 1.3 SRQL: `sensor_kind` filter and field on `in:cameras`, documented.
- [ ] 1.4 Web-NG: Radar label on lists, tiles and the device page.
- [ ] 1.5 Tests: radar, camera, fusion, paired camera, failed read, unknown value, older plugin.

## 2. Radar events (PR 2)

- [ ] 2.1 `AxisMqttEvents`: missing `source` accepted as empty; wrong type still refused.
- [ ] 2.2 `disruption` sets active or cleared; radar fault High only while active.
- [ ] 2.3 Default WebSocket topic filters for a radar; operator filters win.
- [ ] 2.4 Docs: AXIS radar setup in `docs/docs/wasm-plugins.md` (account role, MQTT, topics, profiles).
- [ ] 2.5 Tests with invented payloads for alarm start and end, fault and clear, and a camera event that must not change.

## 3. Panel refresh on authored dashboards (PR 3)

- [ ] 3.1 Reload a panel on its stored interval: 5 second minimum, paused when the tab is hidden, no overlapping loads, stopped on leave.
- [ ] 3.2 Keep the last rows on a failed reload and show the error.
- [ ] 3.3 Tests driven by timer messages, without waiting on the clock.

## 4. Demo dashboard (after `camera_grid` merges)

- [ ] 4.1 Enable event delivery for the radar: MQTT if it can reach the broker, else WebSocket polling.
- [ ] 4.2 Build the dashboard: camera panel, radar panel, events table at 5 seconds. Keep its definition in the deployment, not the repository.
- [ ] 4.3 Verify by walking or driving through the scene: movement in the radar view, camera picture of the same moment, matching new row by event time.
- [ ] 4.4 Remove the loan unit's device, credential and rule before it is returned; confirm it does not come back after the next poll.

## 5. Later: object tracks (own proposal)

- [ ] 5.1 Decide from 0.8 and the demo. If yes: agent metadata reader, JetStream subject, EventWriter storage in StarRocks or CNPG, retention setting (design D4, D5).
- [ ] 5.2 Optional: tracks on a map or floor plan.

## 6. Later: speed per lane (own proposal, needs 5)

- [ ] 6.1 Lane shapes from `getLanes`, lane and speeds on the track summary, panels for current, average and count (design D6).

## 7. Later: radar-steered PTZ (own proposal, needs `add-camera-ptz-control`)

- [ ] 7.1 Scenario alarm sends a camera to a preset (design D7).
- [ ] 7.2 Following an object also needs 5 and a move-to-position command.

## 8. Later: radar channel of fusion cameras

- [ ] 8.1 Offer the second channel as a "Radar view" profile, including in source resolution.
