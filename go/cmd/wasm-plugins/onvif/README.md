# ONVIF Camera WASM Plugin

TinyGo WASI plugin for ONVIF Profile S/T IP cameras and the demo
`onvif-replayer`.

## Bundles

- `onvif-camera` (`plugin.yaml`, entrypoint `run_check`): Queries ONVIF SOAP
  endpoints (`GetDeviceInformation`, `GetCapabilities`, `GetNetworkInterfaces`,
  `GetProfiles`, `GetStreamUri`) using WS-UsernameToken (`PasswordDigest`)
  authentication, emits `serviceradar.plugin_result.v1` camera inventory
  descriptors (`camera_descriptors`), and answers edge camera source resolution
  requests (`serviceradar.camera_source_resolution_request.v1`). A camera whose
  `GetDeviceInformation` call fails or returns no complete
  `GetDeviceInformationResponse` is left out of that run (`inventory_complete`
  is `false`) and named in `collection_error`, because its serial number and
  vendor identify it.
- `onvif-camera-stream` (`plugin.stream.yaml`, entrypoint `stream_camera`):
  Relays H.264 video from the resolved RTSP/RTSPS stream URI into the
  ServiceRadar media host bridge (`serviceradar.camera_stream.v1`).

## Example Configuration (`demo/onvif-replayer`)

```json
{
  "host": "onvif-replayer.demo.svc.cluster.local",
  "scheme": "http",
  "http_port": 8080,
  "device_service_path": "/onvif/device_service"
}
```
