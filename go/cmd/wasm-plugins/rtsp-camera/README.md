# Generic RTSP Camera WASM Plugin

TinyGo WASI plugin for generic RTSP and RTSPS IP cameras as well as multi-path
RTSP servers (such as `demo/rtsp-replayer`).

## Bundles

- `rtsp-camera` (`plugin.yaml`, entrypoint `run_check`): Probes configured RTSP
  targets with `OPTIONS` and `DESCRIBE`, inspects SDP media attributes (codec,
  dimensions, framerate), emits `serviceradar.plugin_result.v1` camera
  inventory descriptors (`camera_descriptors`), and handles edge camera source
  resolution requests (`serviceradar.camera_source_resolution_request.v1`).
- `rtsp-camera-stream` (`plugin.stream.yaml`, entrypoint `stream_camera`):
  Relays H.264 video over RTSP/RTSPS interleaved TCP into the ServiceRadar
  media host bridge (`serviceradar.camera_stream.v1`).

## Example Multi-Path Configuration (`rtsp-replayer`)

```json
{
  "host": "rtsp-replayer.demo.svc.cluster.local",
  "rtsp_scheme": "rtsp",
  "rtsp_port": 8554,
  "cameras": [
    {
      "id": "drone-highway",
      "display_name": "Highway 401 Overpass",
      "stream_path": "/drone-highway"
    },
    {
      "id": "drone-quarry",
      "display_name": "Quarry Excavators",
      "stream_path": "/drone-quarry"
    }
  ]
}
```
