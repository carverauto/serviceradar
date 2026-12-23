# Design: Camera Events UX, Docs, and Demo MQTT Event Emitter

## Decisions

### 1. Keep Events Quick-Filters and Time Controls Pure SRQL Links
- Quick-filter chips (`Camera Events`, `Axis VAPIX`, `Axis MQTT`) and time-window pills (`1h`, `24h`, `7d`) construct standard SRQL query strings and patch `/observability/events?q=...` rather than adding parallel hidden LiveView state.
- Operators can see the exact generated SRQL query in the topbar, edit it, bookmark it, or copy it into alerts/dashboards.
- When the user clicks a time pill or empty-state expansion button (`Expand to 24h` / `Expand to 7d`), only the `time:` token is replaced or added; existing `log_provider:`, `log_name:`, `device_uid:`, and `severity:` filters are preserved.

### 2. Surface Event Mode on Camera Details from Existing `camera_sources.metadata`
- `InventoryIngestor` already persists `descriptor.metadata` into `camera_sources.metadata`.
- `axis-camera` currently writes `metadata.event_mode` only for `mqtt_push`. Writing `metadata.event_mode` for all modes (`pull_websocket`, `mqtt_push`, `disabled`) requires no schema migration and lets `CameraMultiview` expose a normalized `event_ingestion` summary on camera tiles for `/cameras/:id`.

### 3. Stdlib-Only MQTT 3.1.1 Publisher Shared Across Demo Replayers
- `demo/onvif-replayer` and `demo/rtsp-replayer` intentionally depend only on the Go standard library so their scratch OCI images stay small and avoid third-party dependency churn.
- A shared `demo/mqttemitter` package implements minimal MQTT 3.1.1 wire framing (`CONNECT`, `CONNACK`, QoS 0 `PUBLISH`, `PINGREQ`/`PINGRESP`, `DISCONNECT`) over TCP/TLS with optional mTLS client certs and username/password authentication.
- Emission is strictly opt-in (`MQTT_BROKER_ADDR` empty -> no-op) and resilient: broker connection failures log warnings and retry with bounded backoff without crashing the RTSP/ONVIF media pipeline.
- All emitted payloads are 100% synthetic Axis MQTT JSON (`apiVersion: "1.0"`, `topic`, `timestamp`, `serial`, `message`) matching `ServiceRadar.EventWriter.Processors.AxisMqttEvents`.
