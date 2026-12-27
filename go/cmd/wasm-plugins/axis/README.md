# AXIS Camera Plugin

ServiceRadar TinyGo/WASM plugin for AXIS cameras running AXIS OS 10, 11, 12 or legacy firmware.

## Current Scope (v0.8.0)
- [Fleet polling and streaming inventory](#config) with batched VAPIX requests
- VAPIX prefers SHA-256 Digest over MD5 Digest (including batched 401 challenge/response retries per page). It accepts challenges that offer `qop="auth"` or omit `qop`, skips challenges that offer only `auth-int`, and falls back to Basic if no supported Digest challenge remains.
- Basic device identity polling via JSON-RPC `POST /axis-cgi/basicdeviceinfo.cgi` (`getAllProperties` with `getAllUnrestrictedProperties` fallback), enriched with `param.cgi` (`MACAddress`, `Soc`, `Architecture`) and legacy `GET` fallback
- Sensor kind (`sensor_kind`) is derived from `ProdType` in the basic device info response without an extra request: `Security Radar` (case-insensitive) reports `radar`, any other non-empty value reports `camera`, and an empty or absent `ProdType` omits `sensor_kind`.
- PTZ discovery uses one additional `param.cgi` request for `Properties.PTZ` and `PTZ.Support` (channel 1 only). Digital-only cameras report all abilities as false. If the probe runs out of time or returns an inconclusive answer, inventory continues without `ptz`.
- API discovery probe via `POST /axis-cgi/apidiscovery.cgi` (`getApiList`) with legacy `GET` fallback
- Stream endpoint discovery via `POST /axis-cgi/streamprofile.cgi` (`list`) with `param.cgi` / legacy `streamprofile.cgi?list` fallbacks
- A camera without stream profiles reports a `default` H.264 stream at full size. One additional `param.cgi` request reads its picture sizes and adds a smaller `medium-<width>x<height>` stream for camera grids: the largest size of the same shape that is at most 1280 pixels wide. Without a usable answer only `default` is reported.
- Stream profile metadata includes `width` and `height` when the profile specifies a resolution or the camera reports its default picture size. The `bitrate` field gives the MBR maximum or ABR target in bits per second. VBR and camera defaults have no explicit limit to report.
- [Event collection](../../../../docs/docs/wasm-plugins.md#axis-camera-fleets) via WebSocket or native MQTT. In `listen_websocket` mode the agent keeps one connection per camera open and calls `listen_camera_events` for the parts that are specific to AXIS: which cameras to connect to, the login and subscription, and which messages are news. WebSocket requests to `/vapix/ws-data-stream` use Digest or Basic `Authorization` headers (never URL userinfo) and honor `insecure_skip_verify` and `event_topic_filters`.
- Emits compact `serviceradar.plugin_result.v1` summaries, streamed `serviceradar.camera_descriptor.v1` batches (`emit_inventory_batch` with non-secret `source_origin`), and canonical `serviceradar.metric.v1` telemetry for AXIS health metrics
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

The same Wasm artifact exports both bundle variants and on-demand PTZ control:
- `run_check` for discovery/status/event polling
- `listen_camera_events` for [live events](../../../../docs/docs/wasm-plugins.md#live-axis-events)
- `control_camera_ptz` for [camera movement](#camera-movement)
- `stream_camera` for the reference live-media bridge path

Each bundle contains the canonical import shape:
- `plugin.yaml`
- `plugin.wasm`
- optional `config.schema.json`

## Config

Both bundles import all three fleet functions at load time. Keep agents that
do not export them on `axis-camera` 0.1.x.

For rule-based assignments, the agent supplies credentials and inline or
paginated targets in a `serviceradar.plugin_inputs.v1` envelope. The plugin
prefers the IP address and keeps the first target for each distinct HTTP
endpoint after applying credential bindings, ignoring case. Cameras sharing
a host can use different HTTP ports. One target returns a single-camera result.

For multiple targets, each capability has its own fallback:

- `get_target_page` reads up to `batch_size` targets per page. Without that
  grant the plugin can use inline items. A nonempty paginated assignment
  without page access returns a configuration error.
- `http_request_batch` runs concurrent VAPIX requests per page, including
  Digest retries. If the first page cannot use the batch capability, the
  plugin polls sequentially with an eight-second budget.
- `emit_inventory_batch` streams descriptors in chunks and leaves counts in
  `details.metadata.streamed_descriptors` and `streamed_batches`. Without
  that grant the plugin embeds descriptors in `details.camera_descriptors`.
  Check `details.metadata.inventory_truncated` for incomplete embedded inventory.

For [consolidated rules](../../../../docs/docs/wasm-plugins.md#consolidated-credential-rules),
each camera's binding overrides the template defaults before the plugin
applies the target address. The fleet shares one page size and one HTTP
concurrency limit. For each of `batch_size` and `http_batch_concurrency`,
a positive template value takes precedence. Otherwise the plugin uses the
smallest positive value across bindings. See the
[configuration schema](config.schema.json) for limits and defaults.

The camera ID is the first available value in this order: serial number,
normalized MAC (12 uppercase hex digits, excluding all zeros and broadcast),
then the IP address with any port present in the effective HTTP endpoint.
A DNS name can locate a camera but cannot identify it. Without an ID, the
plugin omits the descriptor and skips MQTT client provisioning.

Only cameras reporting `OK` or `WARNING` contribute camera descriptors. Each
descriptor carries its own `availability_status` (`available` for `OK`,
`degraded` for `WARNING`; a disconnected live-event listener turns the check to
`WARNING` while keeping the camera `available`). Health metrics and events carry
the effective HTTP endpoint in `camera_host`. The fleet is `OK` when every
camera is OK, `CRITICAL` when none report OK or WARNING, and `WARNING`
otherwise. The summary counts only OK cameras as successful.

The following example shows fleet settings using `mqtt_push` event mode with
opt-in declarative VAPIX MQTT client provisioning. A port in `host` takes
precedence over `http_port` for VAPIX requests and WebSocket events. RTSP
ignores that port and uses `rtsp_port` independently.

```json
{
  "scheme": "https",
  "http_port": 8443,
  "rtsp_port": 8554,
  "timeout_ms": 10000,
  "discover_streams": true,
  "event_mode": "mqtt_push",
  "manage_camera_mqtt_config": true,
  "mqtt_broker_host": "nats-leaf.site-alpha.example",
  "mqtt_broker_port": 8883,
  "mqtt_use_tls": true,
  "mqtt_username": "axis-site-alpha",
  "mqtt_password_secret_ref": "credentialref:network-credential-secret:00000000-0000-4000-8000-000000000001",
  "mqtt_site_id": "site-alpha",
  "mqtt_qos": 0,
  "event_topic_filters": "tns1:VideoSource/Motion\ntns1:Device/IO/VirtualInput",
  "batch_size": 100,
  "http_batch_concurrency": 32
}
```

`mqtt_password_secret_ref` is a `secretRef` field: select the broker password
from the reusable credential inventory in the plugin settings form, which
stores a `credentialref:network-credential-secret:<id>` reference. The value
above is a synthetic placeholder in that format.

For a `CRITICAL` inventory result, check the summary or `details.collection_error`
for the first endpoint failure or a missing device identity. A 405 from the
optional `streamstatus.cgi` probe does not count as a failed endpoint.

For embedded inventory, the plugin sets `details.inventory_complete` to `true`
only when every configured camera returns a descriptor with OK or warning
status. See
[Missing and removed cameras](../../../../docs/docs/vantage.md#missing-and-removed-cameras).

## Stream Source Resolution

For consolidated assignments, the `stream_camera` relay selects credentials
only when the source URL's RTSP host and port match exactly one target
across all pages. Give cameras sharing a host distinct `rtsp_port` values.

When a camera stream opens, the agent runs `run_check` with the host-owned
config key `_serviceradar_camera_source_resolution_request`
(`serviceradar.camera_source_resolution_request.v1`). For a fleet, an IP
endpoint in `vendor_camera_id` must match exactly one HTTP endpoint.
For other IDs the plugin checks assigned serials and MACs across the fleet.
If none match, it probes only targets without a usable assigned MAC.
Supplying `mac` lets the plugin match an AXIS serial derived from the MAC
without a probe.

The plugin reads the selected camera's stream profiles, rebuilds the address for
the requested `vendor_profile_id` (an empty id selects the first profile), puts
the configured `username`/`password` in the URL userinfo, percent-encoded, and
submits only a `serviceradar.camera_source_resolution.v1` document. For a camera
without stream profiles, `default` (or an empty id) and `medium-<width>x<height>`
are rebuilt directly without another `param.cgi` request. Without
configured credentials the address has no userinfo. An unknown profile is
`source_not_found`, HTTP 401/403 is `authentication_failed`, a host-reported
timeout is `connect_timeout`, and any other transport failure is
`connect_failed`. The failure detail never carries the address or a credential.

Streamed descriptors always omit media paths and credentials. Embedded
inventory reports stream addresses unless the assignment config carries
`"_serviceradar_camera_stream_addresses": "omit"`, which Core sets once it
opens streams through the resolver. With it, every stream and profile reports
`source_origin` (for example `rtsp://192.0.2.20`) and no media path,
`source_url`, `source_url_override` or raw VAPIX response bodies.

## Camera Snapshots

For [camera snapshots](../../../../docs/docs/camera-recording.md#camera-snapshots),
`run_check` handles the [agent snapshot request](../../../pkg/agent/camera_snapshot.go)
without running inventory.

The image is `GET /axis-cgi/jpg/image.cgi?compression=40&resolution=640x360`. A
camera that answers HTTP 400 because it does not offer that size is asked once
more for `640x480`. The account needs only viewer rights. In a fleet, the camera
is matched as it is for stream source resolution. Before asking for the image,
the plugin reads the basic device information of the camera at the selected
address, unless the requested id is that address, and answers
`source_not_found` when a different camera answers there, so a camera replaced
since inventory ran never supplies a still for the one it replaced.

## Camera Movement

`control_camera_ptz` answers one
[agent PTZ request](../../../pkg/agent/camera_ptz_run.go) with a
`serviceradar.camera_ptz.v1` document and never runs inventory. `open` finds the
camera as snapshots do, reads its PTZ abilities and preset names, and returns a
locator that later requests carry so that they skip those steps. Every accepted
request returns the locator again, with the camera's current Digest challenge,
so that the next one needs no `401` first. A stop without a locator repeats the
steps of `open`.

A camera that answers a request with a locator by asking for a login under
another Digest realm gets none, and the answer is `assignment_not_found`. AXIS
realms carry the serial number, so another camera has taken that address.

All commands go to `/axis-cgi/com/ptz.cgi`:

| Request | Arguments |
| --- | --- |
| move | `continuouspantiltmove=<pan>,<tilt>&continuouszoommove=<zoom>` |
| stop | `move=stop`, with `&continuouszoommove=0` when the camera has zoom; only `continuouszoommove=0` when zoom is all it has |
| home | `move=home` |
| preset | `gotoserverpresetname=<name>` |
| list presets | `query=presetposall` |

A move names only axes the camera reports. VAPIX documents `move=stop` for
pan/tilt only, so zoom is stopped by its speed. A camera that has neither
pan/tilt nor presets is not sent `move=stop`, because refusing it would refuse
the zoom stop too. A named preset on a camera without presets, or a blank one,
is `ptz_unsupported` and is not sent. The camera account needs "Viewer with
access to PTZ controls"; otherwise the answer is `ptz_not_permitted`. VAPIX
reports a refusal as HTTP 200 with a body starting `Error:`, which becomes
`camera_control_queue_enabled` when it mentions the queue, `preset_not_found`
for a preset, and `ptz_unsupported` otherwise. A refused stop on a camera with
pan/tilt or zoom is `invalid_response` instead: the camera may still be moving,
and the agent does not retry a stop that is `ptz_unsupported`.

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
