# Change: AXIS radar support

## Why

AXIS radars detect, classify and track people and vehicles in the dark and in
bad weather. They speak the same VAPIX API as AXIS cameras, so ServiceRadar can
already poll one, but it calls it a camera, can lose or misjudge its alarms, and
has no dashboard that shows radar, camera and live events together.

The target model is the AXIS D2110-VE on AXIS OS 13, now on short loan. That unit
may not connect out, as at many secured sites, so events must be pulled from it.

## What Changes

- **Same plugin.** Radar support goes into the existing `axis-camera` plugin.
  No new WASM plugin: identity, RTSP, events, MQTT and credentials are shared.
- **Hardware check first.** A short check on the loan unit settles what the
  public documentation leaves open, before code is written. It must run while the
  loan lasts.
- **A radar is shown as a radar.** The plugin reports `sensor_kind` from the
  product type it already reads. The radar keeps its place in the camera
  inventory, so live view, stills, walls and permissions work as they do for a
  camera, with a Radar label and an `in:cameras sensor_kind:radar` filter.
- **Radar alarms are kept and judged correctly.** Core accepts AXIS MQTT events
  that have no `source` object, and a radar fault that clears is no longer
  rated High. WebSocket polling asks a radar for radar topics by default.
- **Live events without outgoing traffic.** A new event mode lets the agent keep
  one connection open to the device, for sites where MQTT push is not possible.
  Today's polling misses short alarms.
- **Live event table on authored dashboards.** The refresh interval a panel
  already stores starts to work, so an `in:events` table updates by itself.
- **Demo dashboard.** One authored dashboard: a camera panel, a radar panel and
  a table of the latest events from both.
- **Later phases, each approved separately.** Object tracks, speed per lane and
  radar-steered PTZ. Nothing in the demo needs them.

## Impact

- Affected specs: `axis-camera-plugin`, `camera-streaming`,
  `authored-dashboards` (added requirements only).
- Affected code:
  - Plugin: `go/cmd/wasm-plugins/axis`. Agent: plugin runtime in `go/pkg/agent`.
  - Core: `Camera.Source`, `Camera.InventoryIngestor`, one migration,
    `EventWriter.Processors.AxisMqttEvents`.
  - SRQL: `rust/srql/src/query/camera_sources.rs`.
  - Web-NG: camera labels, `live/authored_dashboard_live`.
- Related pending changes:
  - `add-camera-walls-and-dashboard-catalog`: supplies the `camera_grid` panel
    (task 4.1, merged). The demo dashboard uses it.
  - `add-camera-recording-rules`: its rule queries may now also filter on
    `sensor_kind`; its spec and design list the field.
  - `add-wasm-fleet-scale-and-mqtt-event-ingestion`: supplies the MQTT listener
    and `mqtt_push`, still the choice where a device can reach a broker.
  - `add-showcase-demo-portfolio`: its packages already have live event
    subscriptions. This change does not need a package.
  - `add-camera-ptz-control`: radar-steered PTZ depends on it.
  - `add-camera-audio`: no overlap; its AXIS audio probe also runs on a radar.
- Tracks are not part of this. On this model only the RTSP metadata track carries
  them; the event WebSocket does not.
- Credentials stay in the CNPG credential model with the existing `axis`
  provider. No new Helm value.
- Older plugins and agents keep working; a source without `sensor_kind` is a
  camera.
