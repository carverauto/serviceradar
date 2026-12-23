# Change: Add Camera Events Operator UX, SRQL/Axis Docs, and Demo MQTT Event Emitter

## Why
Operators who do not already know exact SRQL tokens (`in:events log_provider:axis-camera log_name:mqtt_events time:last_7d`) have no discoverable way in the UI to view camera events or see whether a camera is using VAPIX WebSocket or MQTT push ingestion. On `/observability/events`, the summary cards default to `last_7d` while an unqualified `in:events` table query defaults to `last_1h`, producing a confusing empty state with no time-window controls or quick filters. In addition, the Axis VLT lab cameras used in `demo` disallow outbound traffic, so operators cannot see live MQTT camera events end-to-end in `demo` without a synthetic MQTT emitter on the demo camera replayers. Finally, `docs/docs/` does not yet document camera event SRQL queries, the implicit `in:events` `last_1h` default, Axis fleet-scale multi-rule consolidation, NATS MQTT ingestion, or Bulk Camera Import.

## What Changes
- **Observability Events UX (`elixir/web-ng`)**:
  - Add discoverable quick-filter buttons on `/observability/events` (`Camera Events`, `Axis VAPIX`, `Axis MQTT`) alongside `All Events` and `Critical/High`.
  - Add explicit time-window selector pills (`1h`, `24h`, `7d`) in the Events panel header and a one-click empty-state expansion action (`Expand to 24h` / `Expand to 7d`) when a query returns zero rows under the default `last_1h` window.
- **Vantage Camera UI (`elixir/web-ng`)**:
  - Add a **Camera Events** link on `/cameras` opening `/observability/events` pre-filtered to camera events over `last_24h`.
  - Add a per-camera **Events** link on `/cameras/:id` pre-filtered to that camera's `device_uid` over `last_24h`.
  - Render an event-ingestion mode/status badge (`VAPIX WebSocket`, `MQTT Connected`, `MQTT Disconnected`, `MQTT Unsupported`, `MQTT Push`, `Events Disabled`) on `/cameras/:id` from `camera_sources.metadata`.
- **Axis Plugin Descriptor Metadata (`go/cmd/wasm-plugins/axis`)**:
  - Always attach `event_mode` on emitted camera descriptors (`pull_websocket`, `mqtt_push`, or `disabled`), not only when `event_mode == "mqtt_push"`.
- **Demo Camera Replayer MQTT Emitter (`demo/mqttemitter`, `demo/onvif-replayer`, `demo/rtsp-replayer`)**:
  - Add a shared, stdlib-only MQTT 3.1.1 over TLS publisher package (`demo/mqttemitter`) that emits synthetic Axis-format MQTT event JSON to `<prefix>/<site>/<serial>/<event_slug>` (default `mqtt/events/axis/demo/<serial>/<event_slug>`).
  - Wire opt-in MQTT event emission (inactive unless `MQTT_BROKER_ADDR` is configured) into both `demo/onvif-replayer` and `demo/rtsp-replayer` so `demo` can continuously exercise NATS MQTT `:8883` -> JetStream `MQTT_EVENTS` -> `AxisMqttEvents` -> StarRocks `events` -> `/observability/events`.
- **Documentation (`docs/docs/`)**:
  - Update `srql-language-reference.md` and `srql-cookbook.md` with `in:events` default time window behavior, `log_provider` / `log_name` / `device_uid` camera event filters, and `in:camera_sources` / `in:cameras` recipes.
  - Update `wasm-plugins.md` and `vantage.md` with Axis event ingestion modes (`event_mode`), NATS MQTT ingestion, and camera event visibility from `/cameras` and `/cameras/:id`.

## Impact
- Affected specs: `observability-signals`, `camera-streaming`, `axis-camera-plugin`, `nats-mqtt-event-ingestion`, `srql`
- Affected code:
  - `elixir/web-ng/lib/serviceradar_web_ng_web/live/log_live/`
  - `elixir/web-ng/lib/serviceradar_web_ng_web/live/camera_live/`
  - `elixir/web-ng/lib/serviceradar_web_ng_web/camera_multiview.ex`
  - `go/cmd/wasm-plugins/axis/mqtt_config.go`
  - `demo/mqttemitter/`, `demo/onvif-replayer/`, `demo/rtsp-replayer/`
  - `docs/docs/`
