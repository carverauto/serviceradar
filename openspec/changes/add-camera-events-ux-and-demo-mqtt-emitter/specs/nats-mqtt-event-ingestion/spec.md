## ADDED Requirements

### Requirement: Opt-In Synthetic Axis MQTT Event Emission for Demo Camera Replayers
Demo camera replayers (`demo/onvif-replayer` and `demo/rtsp-replayer`) SHALL support an opt-in, stdlib-only MQTT 3.1.1 over TLS publisher that emits synthetic Axis-format MQTT event payloads to `<prefix>/<site>/<serial>/<event_slug>` (default `mqtt/events/axis/demo/<serial>/<event_slug>`) when `MQTT_BROKER_ADDR` is configured.

#### Scenario: MQTT emitter remains disabled when MQTT_BROKER_ADDR is unset
- **GIVEN** `demo/onvif-replayer` or `demo/rtsp-replayer` starts without `MQTT_BROKER_ADDR` configured
- **WHEN** the replayer initializes
- **THEN** no MQTT network connection is attempted and existing RTSP/ONVIF media serving runs unchanged.

#### Scenario: Demo replayer publishes synthetic Axis MQTT events over MQTT 3.1.1
- **GIVEN** `MQTT_BROKER_ADDR` is configured with optional TLS/mTLS and credentials
- **WHEN** the emitter runs on its configured interval
- **THEN** it connects to the broker via MQTT 3.1.1 (`CONNECT` / `CONNACK`), publishes valid synthetic Axis MQTT JSON payloads (`apiVersion`, `topic`, `timestamp`, `serial`, `message`) to `<MQTT_TOPIC_PREFIX>/<MQTT_SITE>/<serial>/<event_slug>`, and reconnects with bounded backoff on disconnect without terminating the media server.
