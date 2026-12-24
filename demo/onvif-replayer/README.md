# ONVIF Replayer (Demo Virtual ONVIF Camera)

Serves an ONVIF Profile S/T SOAP camera facade on `:8080` backed by looping
H.264 (no B-frames) RTSP streams on `:8554` via MediaMTX and ffmpeg.

## Endpoints

- `GET /healthz` — JSON readiness probe
- `POST /onvif/device_service` — `GetSystemDateAndTime`, `GetDeviceInformation`,
  `GetCapabilities`, `GetServices`, `GetNetworkInterfaces`
- `POST /onvif/media_service` — `GetProfiles`, `GetStreamUri`, `GetSnapshotUri`
- `GET /snapshot/<profile_token>.jpg` — live JPEG snapshot

## Clip & Synthetic Modes

- **Clip loop mode:** set `ONVIF_CLIP_PATH=/var/lib/replayer/clips/checkout.mp4`
  (or per-profile `clip_path` in `ONVIF_PROFILES_JSON`) to loop an H.264
  no-B-frame MP4 clip with `-stream_loop -1 -c copy`.
- **Synthetic mode (default):** when no clip file is present, ffmpeg synthesizes
  an H.264 (`-bf 0`) `testsrc2` stream matching each profile's resolution and
  framerate so the replayer runs with zero external storage dependencies.

## Synthetic Axis MQTT Event Emission (Opt-In)

When `MQTT_BROKER_ADDR` is set (for example,
`serviceradar-nats.demo.svc.cluster.local:8883`), `onvif-replayer` runs a
background MQTT 3.1.1 publisher that emits synthetic AXIS OS MQTT event JSON
payloads to `<MQTT_TOPIC_PREFIX>/<MQTT_SITE>/<serial>/<event_slug>` (default
`mqtt/events/axis/demo/<serial>/<event_slug>`). When `MQTT_BROKER_ADDR` is
unset, the emitter is inactive.

| Env var | Default | Description |
| --- | --- | --- |
| `MQTT_BROKER_ADDR` | *(unset)* | Broker `host:port`; enables the emitter when non-empty |
| `MQTT_TOPIC_PREFIX` | `mqtt/events/axis` | MQTT topic prefix mapped to NATS subjects |
| `MQTT_SITE` | `demo` | Site segment in `mqtt/events/axis/<site>/<serial>/<event>` |
| `MQTT_CLIENT_ID` | `onvif-replayer` | MQTT 3.1.1 client identifier |
| `MQTT_CAMERA_SERIALS` | `ONVIF_SERIAL_NUMBER` | Comma-separated camera serials to cycle through |
| `MQTT_INTERVAL_SECONDS` | `15` | Seconds between synthetic events (`>= 1`) |
| `MQTT_TLS_ENABLED` | `true` | Use TLS (`false` for isolated plaintext labs only) |
| `MQTT_TLS_CA_FILE` | *(system roots)* | PEM CA bundle path |
| `MQTT_TLS_CERT_FILE` / `MQTT_TLS_KEY_FILE` | *(unset)* | Optional mTLS client certificate and key paths (set both together) |
| `MQTT_TLS_SERVER_NAME` | *(`MQTT_BROKER_ADDR` host)* | Optional TLS SNI / certificate verification server name |
| `MQTT_TLS_INSECURE_SKIP_VERIFY` | `false` | Skip TLS server certificate verification (lab/demo only) |
| `MQTT_USERNAME` / `MQTT_PASSWORD` | *(unset)* | Optional credentials (also supports `*_FILE` variants; `MQTT_PASSWORD` requires `MQTT_USERNAME`) |

## Build and publish

```sh
bazel test --config=remote //demo/onvif-replayer:onvif_replayer_test
bazel build --config=remote //demo/onvif-replayer:image
```

Do not push from a workstation. Publish a signed, promoted image through
[`.github/workflows/publish-onvif-replayer.yml`](../../.github/workflows/publish-onvif-replayer.yml)
(`image` defaults to `onvif-replayer`):

```sh
gh workflow run publish-onvif-replayer.yml --ref staging
```
