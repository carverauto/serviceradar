Phases 1 to 4 are one PR each, about 500 lines including tests, through the
no-mistakes gate. Load `test-audit` before writing tests. Phases 6 to 8 are not
approved by this change; each gets its own proposal.

## 0. Hardware check on the loan unit (no code, before the loan ends)

The owner runs it and types every password. Notes stay out of the repository.
Fixtures are invented from the shape learned here, never copied: no serial,
address, name, position, build number or captured payload.

- [ ] 0.1 Before any change, note profile, scenarios and stream settings. Load the AXIS recording and restart. Confirm objects move in the radar view; note loop length and whether times are current.
- [ ] 0.2 Record `ProdType` with and without login, the radar entries in API discovery, and the role each call needs.
- [ ] 0.3 Connect the device in ServiceRadar with the current plugin: result status, device, stream profiles, still image, live view on `/cameras` (codec, size, frame rate).
- [ ] 0.4 Try the built-in speed overlay and check that it shows in the relayed view.
- [ ] 0.5 Set one area scenario. Over the event WebSocket record topic spelling, accepted filters, whether `source` is present, value types, topics per alarm, and what is replayed on connect.
- [ ] 0.6 Use `sendAlarmEvent` (Operator) and compare with a recorded alarm.
- [ ] 0.7 Read the RTSP metadata track for 10 minutes: frames and bytes per second, objects at once, fields, sources, alarms seen beside it.
- [ ] 0.8 List the Data Hub topics and note whether any object topic is offered.
- [ ] 0.9 In road monitoring repeat 0.5 briefly and read the lanes. Restore everything from 0.1.
- [ ] 0.10 Turn on the current WebSocket sampling for 15 minutes and count alarms stored against alarms seen in 0.7's tool.
- [ ] 0.11 Remove the scenario, accounts and SSH access from the device, and its device, credential and rule from ServiceRadar. Confirm it does not come back after the next poll.
- [ ] 0.12 Update the assumed facts in `design.md` by class, without device data.

## 1. A radar is shown as a radar (PR 1)

- [x] 1.1 Plugin: derive `sensor_kind` from `ProdType` (design D2) for single and fleet polling.
- [x] 1.2 Core: nullable `camera_sources.sensor_kind`, migration, ingest rules.
- [x] 1.3 SRQL: `sensor_kind` filter and field on `in:cameras`, documented.
- [x] 1.4 Web-NG: Radar label wherever a camera is listed or viewed: lists, tiles, dashboard camera panels, the pin picker, relay sessions, search results, recording settings and the device page.
- [x] 1.5 Tests: radar, camera, empty type, unknown value, older plugin.
- [x] 1.6 Core: recording rules may filter on `sensor_kind`.

## 2. Radar events (PR 2)

- [x] 2.1 `AxisMqttEvents`: missing `source` accepted as empty; wrong type still refused.
- [x] 2.2 `disruption` sets active or cleared; radar fault High only while active.
- [x] 2.3 Default WebSocket topic filters for a radar; operator filters win.
- [x] 2.4 Docs: AXIS radar setup in `docs/docs/wasm-plugins.md` (account role, event modes, topics, profiles).
- [x] 2.5 Tests with invented payloads for alarm start and end, fault and clear, and a camera event that must not change.

## 3. Live event listener (PR 3)

- [x] 3.1 Plugin: `listen_websocket` event mode with an entrypoint the agent calls while it holds the connections; send only changed states after connect (design D3).
- [x] 3.2 Agent: keep it running per device; growing reconnect delays; stop when the assignment is removed; count it against connection limits.
- [x] 3.3 Report a device whose listener is not connected.
- [x] 3.4 Tests with an invented WebSocket server: replay, short alarm, reconnect, login refused, removal. No timed waits.
- [x] 3.5 If agent and plugin together pass about 500 lines, split into two PRs, agent first.

## 4. Panel refresh on authored dashboards (PR 4)

- [ ] 4.1 Reload a panel on its stored interval: 5 second minimum, paused when the tab is hidden, no overlapping loads, stopped on leave.
- [ ] 4.2 Keep the last rows on a failed reload and show the error.
- [ ] 4.3 Tests driven by timer messages, without waiting on the clock.

## 5. Demo dashboard

- [ ] 5.1 Enable event delivery for the radar: MQTT if it can reach the broker, else the listener.
- [ ] 5.2 Build the dashboard: camera panel, radar panel, events table at 5 seconds. Keep its definition in the deployment, not the repository.
- [ ] 5.3 Verify that a movement in the radar view gives a new row within 10 seconds without a reload. With a recording as input, do not claim that camera and radar show the same scene (design D9).

## 6. Later: object tracks (own proposal)

- [ ] 6.1 Decide from 0.7 and the demo. If yes: agent metadata reader, JetStream subject, EventWriter storage in StarRocks or CNPG, retention setting (design D4, D5).
- [ ] 6.2 Optional: tracks on a map or floor plan.

## 7. Later: speed per lane (own proposal, needs 6)

- [ ] 7.1 Lane shapes from `getLanes`, lane and speeds on the track summary, panels for current, average and count (design D6).

## 8. Later: radar-steered PTZ (own proposal, needs `add-camera-ptz-control`)

- [ ] 8.1 Scenario alarm sends a camera to a preset (design D7).
- [ ] 8.2 Following an object also needs 6 and a move-to-position command.

## 9. Later: radar channel of fusion cameras

- [ ] 9.1 Offer the second channel as a "Radar view" profile, including in source resolution.
