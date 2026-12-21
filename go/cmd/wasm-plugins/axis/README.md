# AXIS Camera Plugin

ServiceRadar TinyGo/WASM plugin for AXIS cameras running AXIS OS 10, 11, 12 or legacy firmware.

## Current Scope
- VAPIX prefers SHA-256 Digest over MD5 Digest. It accepts challenges that offer `qop="auth"` or omit `qop`, skips challenges that offer only `auth-int`, and falls back to Basic if no supported Digest challenge remains.
- Basic device identity polling via JSON-RPC `POST /axis-cgi/basicdeviceinfo.cgi` (`getAllProperties` with `getAllUnrestrictedProperties` fallback), enriched with `param.cgi` (`MACAddress`, `Soc`, `Architecture`) and legacy `GET` fallback
- API discovery probe via `POST /axis-cgi/apidiscovery.cgi` (`getApiList`) with legacy `GET` fallback
- Stream endpoint discovery via `POST /axis-cgi/streamprofile.cgi` (`list`) with `param.cgi` / legacy `streamprofile.cgi?list` fallbacks and default H.264 RTSP profile synthesis when no custom stream profiles are configured
- Optional AXIS websocket event collection (`/vapix/ws-data-stream`) mapped to OCSF events
  - Authenticates via Digest or Basic `Authorization` headers (never URL userinfo) and honors `insecure_skip_verify`
  - Skips `events:configure` acknowledgments and maps `events:notify` frames with topic, timestamp, and source metadata
  - Supports comma/newline topic filters through `event_topic_filters`
- Emits `serviceradar.plugin_result.v1` summary/details plus canonical
  `serviceradar.metric.v1` telemetry for AXIS health metrics
- The [streaming package](plugin.stream.yaml) runs `stream_camera`. It checks device identity over VAPIX before relaying a single H.264 track over RTSP/TCP with interleaved RTP. RTSP negotiates authentication separately from HTTP.
- Includes a narrow `goxis`-derived parser helper (`internal/axisref`) for key=value payload parsing

## Build

```bash
./build.sh
```

Output:
- `bazel-bin/build/wasm_plugins/axis_camera_bundle.zip`
- `bazel-bin/build/wasm_plugins/axis_camera_bundle.sha256`
- `bazel-bin/build/wasm_plugins/axis_camera_stream_bundle.zip`
- `bazel-bin/build/wasm_plugins/axis_camera_stream_bundle.sha256`

The same Wasm artifact exports both bundle variants:
- `run_check` for discovery/status/event polling
- `stream_camera` for the reference live-media bridge path

Each bundle contains the canonical import shape:
- `plugin.yaml`
- `plugin.wasm`
- optional `config.schema.json`

## Config

For rule-based assignments, the agent supplies the credentials and camera
targets in a `serviceradar.plugin_inputs.v1` envelope. One assignment can poll
all cameras in `inputs[].items[]` that share the same credentials and settings.
The plugin prefers the IP address and keeps the first item for each distinct
host, ignoring case.

With one target, `run_check` returns the single-camera result. With multiple
targets, it polls cameras in input order, sharing an eight-second polling
budget across the remaining cameras. Fleet polling limits each VAPIX response
to 512 KiB. Cameras still waiting when the budget runs out are skipped.

Only cameras reporting `OK` or `WARNING` contribute to the fleet's
`details.camera_descriptors` and `details.streams`. Each descriptor carries
its own `availability_status` (`available` for `OK`, `degraded` for `WARNING`).
Health metrics and events carry `camera_host` so you can identify the camera.
The fleet is `OK` when every camera is OK, `CRITICAL` when none report OK or
WARNING, and `WARNING` otherwise. The summary counts only OK cameras as
successful.

The following example shows inventory settings for a camera behind a proxy.
A port in `host` takes precedence over `http_port` for VAPIX requests and
WebSocket events. RTSP ignores that port and uses `rtsp_port` independently.

```json
{
  "scheme": "https",
  "http_port": 8443,
  "rtsp_port": 8554,
  "timeout_ms": 10000,
  "discover_streams": true,
  "collect_events": true,
  "event_topic_filters": "tns1:VideoSource/Motion\ntns1:Device/IO/VirtualInput",
  "event_sources": "events"
}
```

For a `CRITICAL` inventory result, check the summary or `details.collection_error`
for the first endpoint failure or a missing device identity. A 405 from the
optional `streamstatus.cgi` probe does not count as a failed endpoint.

`details.inventory_complete` is `true` only when the device identity was read
and the result carries camera descriptors. ServiceRadar marks a camera source
missing only after a complete inventory stops listing it, so a failed poll never
removes a camera.

## Stream Source Resolution

When a camera stream opens, the agent runs `run_check` with the host-owned
config key `_serviceradar_camera_source_resolution_request`
(`serviceradar.camera_source_resolution_request.v1`). For a fleet, the plugin
matches `vendor_camera_id` against the supplied serial, MAC address, host,
hostname or device UID. If no identifier matches, it probes only cameras
whose input lacks a MAC address. Including `mac` in device rows lets the
plugin match an AXIS serial derived from the MAC without an identity probe.

The plugin reads the selected camera's stream profiles, rebuilds the address for
the requested `vendor_profile_id` (an empty id selects the first profile), puts
the configured `username`/`password` in the URL userinfo, percent-encoded, and
submits only a `serviceradar.camera_source_resolution.v1` document. Without
configured credentials the address has no userinfo. An unknown profile is
`source_not_found`, HTTP 401/403 is `authentication_failed`, a host-reported
timeout is `connect_timeout`, and any other transport failure is
`connect_failed`. The failure detail never carries the address or a credential.

Inventory runs report stream addresses unless the assignment config carries
`"_serviceradar_camera_stream_addresses": "omit"`, which Core sets once it
opens streams through the resolver. With it, every stream and profile reports
`source_origin` (for example `rtsp://192.0.2.20`) and no media path,
`source_url`, `source_url_override` or raw VAPIX response bodies.

## Required Capabilities

See `capabilities` and `permissions` in the [inventory](plugin.yaml) and
[streaming](plugin.stream.yaml) manifests for the required host functions,
allowed networks and ports.

## Notes
- This plugin intentionally does not depend on full `goxis` runtime packages because they include ACAP/native/cgo paths that do not fit TinyGo/WASM constraints.
- The helper in `internal/axisref` is adapted from `goxis` (MIT) parsing logic only.
- A separate ServiceRadar `goxis` fork is not currently needed; the in-tree extracted helper is sufficient for the WASM-safe parsing surface we actually use.
- Compatibility notes are in `GOXIS_COMPATIBILITY.md`.
- Exact copied/adapted source provenance is listed in `EXTRACTION_MANIFEST.md`.
