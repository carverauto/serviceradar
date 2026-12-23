## 1. Observability Events UX (`elixir/web-ng`)
- [x] 1.1 Add SRQL time-window and camera-event query helpers in `LogLive.EventSummary` (`explicit_time_token/1`, `effective_list_time/1`, `replace_time_window/2`, `active_camera_preset/1`, `camera_events_query/2`, `device_events_query/2`).
- [x] 1.2 Add `Camera Events`, `Axis VAPIX`, and `Axis MQTT` quick-filter chips and `1h` / `24h` / `7d` time-window pills to `/observability/events` (`LogLive.Index` / `LogLive.Page`).
- [x] 1.3 Enhance the `/observability/events` empty state to explain the active `last_1h` default window and offer one-click `Expand to 24h` and `Expand to 7d` buttons preserving existing filters.
- [x] 1.4 Verify SRQL catalog `events` entity exposes `log_provider`, `log_name`, and `device_uid` filter fields.
- [x] 1.5 Add unit/LiveView tests covering the query helpers, quick filters, time-window preservation, and empty-state expansion.

## 2. Vantage Camera Events & Ingestion Status UX (`elixir/web-ng`)
- [x] 2.1 Include `device_uid` and normalized `event_ingestion` metadata on camera tiles built in `CameraMultiview`.
- [x] 2.2 Add a **Camera Events** link to the `/cameras` toolbar (`CameraLive.Index`).
- [x] 2.3 Add a per-camera **Events** link and **Event Ingestion** badge (`VAPIX WebSocket`, `MQTT Connected`, `MQTT Disconnected`, `MQTT Push`, `Events Disabled`) to `/cameras/:id` (`CameraLive.Show`).
- [x] 2.4 Add focused tests in `CameraMultiview` verifying normalized `event_ingestion` badge states.
- [ ] 2.5 Add LiveView tests in `CameraLive.Show` / `CameraLive.Index` verifying the events links and event-ingestion badge rendering.

## 3. Axis Plugin Descriptor `event_mode` Metadata (`go/cmd/wasm-plugins/axis`)
- [x] 3.1 Update `attachMQTTDescriptorMetadata` in `go/cmd/wasm-plugins/axis/mqtt_config.go` to attach `event_mode` for `pull_websocket`, `mqtt_push`, and `disabled`.
- [x] 3.2 Extend `go/cmd/wasm-plugins/axis/mqtt_config_test.go` to assert descriptor `event_mode` across all three modes.

## 4. Demo Replayer Synthetic MQTT Event Emitter (`demo/`)
- [x] 4.1 Implement stdlib-only MQTT 3.1.1 over TLS publisher and synthetic Axis MQTT event generator in `demo/mqttemitter/` with Bazel targets and unit tests against a mock broker.
- [x] 4.2 Wire opt-in MQTT emitter startup into `demo/onvif-replayer` (`config.go`, `replayer.go`, `BUILD.bazel`); env config parsing is covered by `demo/mqttemitter` tests.
- [x] 4.3 Wire opt-in MQTT emitter startup into `demo/rtsp-replayer` (`replayer.go`, `BUILD.bazel`); env config parsing is covered by `demo/mqttemitter` tests.

## 5. Operator & SRQL Documentation (`docs/docs/`)
- [x] 5.1 Update `docs/docs/srql-language-reference.md` and `docs/docs/srql-cookbook.md` with `in:events` default time window, camera event SRQL filters (`log_provider:axis-camera`, `log_name:vapix_events`, `log_name:mqtt_events`), and camera inventory examples.
- [x] 5.2 Update `docs/docs/wasm-plugins.md` and `docs/docs/vantage.md` for Axis event ingestion modes, NATS MQTT ingestion, and camera event visibility.
- [ ] 5.3 Update `docs/docs/camera-recording.md`, `docs/docs/credentials.md`, and `docs/docs/helm-configuration.md` for Axis fleet polling, multi-rule consolidation, Bulk Camera Import, and demo MQTT event emission.

## 6. Verification & Rollout
- [ ] 6.1 Run remote Bazel tests for touched Go and Elixir targets, `openspec validate add-camera-events-ux-and-demo-mqtt-emitter --strict`, and `no-mistakes axi run --yes`.
- [ ] 6.2 Merge PR once CI passes and roll updates to `demo` to verify end-to-end live MQTT events and UI/UX.
