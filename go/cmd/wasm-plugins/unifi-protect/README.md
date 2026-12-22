# UniFi Protect Camera Plugin

ServiceRadar TinyGo/WASM plugin for UniFi Protect cameras.

## Current Scope
- Protect controller bootstrap polling for camera inventory
- Normalized camera descriptors and stream profile metadata
- PTZ discovery reports presets only because the public API lacks continuous movement and zoom. A matching bootstrap record takes precedence over the public API record. If `featureFlags.isPtz` is absent, the plugin looks for the word "PTZ" in the vendor model (`marketName` or `type`). A null or malformed flag suppresses the report. The bootstrap flag remains unconfirmed on a real PTZ camera.
- Optional API-key, cookie, or local-account login bootstrap for controller access
- Narrow `stream_camera` entrypoint that resolves RTSP or RTSPS stream aliases and relays media through the existing Wasm camera media bridge

## Build

```bash
./build.sh
```

Output:
- `bazel-bin/build/wasm_plugins/unifi_protect_camera_bundle.zip`
- `bazel-bin/build/wasm_plugins/unifi_protect_camera_bundle.sha256`
- `bazel-bin/build/wasm_plugins/unifi_protect_camera_stream_bundle.zip`
- `bazel-bin/build/wasm_plugins/unifi_protect_camera_stream_bundle.sha256`

The same Wasm artifact exports both bundle variants:
- `run_check` for discovery/status/inventory polling
- `stream_camera` for live-media relay bootstrap

Each bundle contains the canonical import shape:
- `plugin.yaml`
- `plugin.wasm`
- optional `config.schema.json`

## Config

Do not put passwords or API keys in the plugin assignment form. Create a UniFi
Protect credential rule in [Credential Management](../../../../docs/docs/credentials.md). The rule
materializes host and auth into the plugin. See `docs/docs/unifi-protect.md`.

Runtime config after materialization looks like:

```json
{
  "host": "udm.example.local",
  "scheme": "https",
  "api_key_secret_ref": "credentialref:network-credential-secret:<id>",
  "insecure_skip_verify": true,
  "timeout_ms": 30000,
  "bootstrap_path": "/proxy/protect/api/bootstrap",
  "login_path": "/api/auth/login",
  "rtsp_port": 7447
}
```

## Notes
- This first slice targets the common Protect bootstrap path and RTSP relay alias discovery.
- The current live-media path is intentionally narrow: RTSP alias resolution and interleaved RTP-over-RTSP transport over the existing shared SDK + media bridge.
- Discovery prefers the Protect integration camera API on newer controllers for every auth mode, and falls back to the legacy bootstrap route when the integration endpoint is unavailable.
- API-key discovery on newer controllers may return `rtsps://` stream URLs; the current shared SDK transport now supports those sources.
- Set `insecure_skip_verify: true` when the controller or RTSPS relay uses a self-signed certificate.
- When `relay.source_url` is absent, the streaming path requires both `relay.camera_source_id` and `relay.stream_profile_id`; it does not guess across the bootstrap payload.
- If Protect omits a per-camera host in bootstrap, RTSP alias fallback uses the configured controller host.
- The plugin sets `details.inventory_complete` to `true` only when it reads the controller snapshot (integration API or bootstrap) without error and every camera has an ID or a MAC address. See [Missing and removed cameras](../../../../docs/docs/vantage.md#missing-and-removed-cameras).
- Future slices can expand event ingestion and broader controller auth/session variants without changing the host ABI.

## Stream Source Resolution

A stream address is a secret: a Protect RTSP alias works as a bearer token.
ServiceRadar does not store it. When a camera stream opens, the agent runs
`run_check` with the host-owned config key
`_serviceradar_camera_source_resolution_request`
(`serviceradar.camera_source_resolution_request.v1`, naming the
`vendor_camera_id` and `vendor_profile_id` this plugin reported). The plugin
then does no inventory work and submits only a
`serviceradar.camera_source_resolution.v1` document:

- A quality profile (`high`, `medium`, `low`, `package`) is read from
  `GET /proxy/protect/integration/v1/cameras/{id}/rtsps-stream`, with
  `enableSrtp` removed. Only when that request answers HTTP 404 (the
  controller has no integration API or does not know that id) is the bootstrap
  used instead. Any other status, or an unreadable body, is `connect_failed`
  with no fallback, and a document without the requested quality is
  `source_not_found`.
- A channel id is read from the bootstrap `channels[].rtspAlias`
  (`rtsp://<camera host>:<rtsp_port>/<alias>`). The camera may be named by its
  Protect id or, when it has none, its MAC.
- The plugin only reads; it never creates or enables a stream. An unknown
  camera or profile, or a profile with RTSP disabled, is `source_not_found`.
- HTTP 401/403 is `authentication_failed`; a host-reported timeout is
  `connect_timeout`; any other transport failure is `connect_failed`, because
  the agent reports DNS, refused, unreachable and TLS failures with one error
  code. The failure detail never carries the address, alias or a credential,
  and the plugin never logs the address.

Inventory runs report addresses unless the assignment config carries
`"_serviceradar_camera_stream_addresses": "omit"`, which Core sets once it
opens streams through the resolver. With it, every stream and profile reports
`source_origin` (`scheme://host:port`) and no `source_url`,
`source_url_override`, `streams[].url`, `cameras[].channels`, alias metadata or
raw controller response bodies.

## Camera Snapshots

For [camera snapshots](../../../../docs/docs/camera-recording.md#camera-snapshots),
`run_check` handles the [agent snapshot request](../../../pkg/agent/camera_snapshot.go)
without running inventory.

The image is
`GET /proxy/protect/integration/v1/cameras/{id}/snapshot?highQuality=false`. A
controller without that API answers HTTP 404 and is asked for
`/proxy/protect/api/cameras/{id}/snapshot` instead. Configure `api_key`: an
assignment that signs in with a username and password answers `api_key_required`,
because a sign-in for every still would reach the controller's login limit.

## Live Controller Smoke Test

You can validate the plugin against a real Protect controller with the gated Go smoke test:

```bash
cd go/cmd/wasm-plugins/unifi-protect

UNIFI_PROTECT_LIVE_HOST=udm.example.local \
UNIFI_PROTECT_LIVE_SCHEME=https \
UNIFI_PROTECT_LIVE_USERNAME=local-admin \
UNIFI_PROTECT_LIVE_PASSWORD=secret \
UNIFI_PROTECT_LIVE_INSECURE=1 \
UNIFI_PROTECT_LIVE_COLLECT_EVENTS=1 \
UNIFI_PROTECT_LIVE_CAMERA_SOURCE_ID=<camera-id-or-mac> \
UNIFI_PROTECT_LIVE_STREAM_PROFILE_ID=<channel-id-or-name> \
go test -run TestProtectLiveControllerSmoke -v
```

Supported auth inputs:
- `UNIFI_PROTECT_LIVE_API_KEY`
- `UNIFI_PROTECT_LIVE_COOKIE`
- or `UNIFI_PROTECT_LIVE_USERNAME` + `UNIFI_PROTECT_LIVE_PASSWORD`

Useful optional inputs:
- `UNIFI_PROTECT_LIVE_BOOTSTRAP_PATH`
- `UNIFI_PROTECT_LIVE_LOGIN_PATH`
- `UNIFI_PROTECT_LIVE_TIMEOUT`
- `UNIFI_PROTECT_LIVE_RTSP_PORT`
- `UNIFI_PROTECT_LIVE_EVENT_SOURCES`
- `UNIFI_PROTECT_LIVE_INSECURE=1` for self-signed TLS during local validation
