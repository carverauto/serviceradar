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

## Build

```sh
bazel test --config=remote //demo/onvif-replayer:onvif_replayer_test
bazel build --config=remote //demo/onvif-replayer:image
bazel run //demo/onvif-replayer:image_push
```
