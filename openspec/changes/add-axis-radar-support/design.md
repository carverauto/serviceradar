## Context

Labels: **D** = stated in public AXIS documentation, **A** = assumed, to be
settled by the hardware check (tasks, phase 0).

### AXIS facts

| Fact | | Source |
| --- | --- | --- |
| Radars use VAPIX; device information, event, MQTT and RTSP APIs are the camera ones | D | [1] |
| `Properties.Radar.Radar=yes` marks a product with a radar | D | [2] |
| `root.ImageSource.I#.Type=Radar` marks a radar video channel (documented for a radar-video fusion camera) | D; A for a D2110-VE | [3] |
| API discovery lists `radar-properties`, `radar-control2`, `radar-analytics2` | D | [4][5] |
| Value of `ProdType` on a radar | A, not published | |
| Configuration: `radar/control.cgi` (scenarios), `radar/radaranalytics.cgi` (profile, lanes, sensitivity, mounting) | D | [5] |
| The radar draws its view as an ordinary video stream: grid, tracks, trails, optional reference map | D | [6][7] |
| D2110-VE video: H.264, H.265, MJPEG, 640x360 to 1920x1080, up to 10 fps | D | [8] |
| Alarm topic `tnsaxis:RadarSource/MotionAlarm/Channel<X>Profile<Y>`, stateful, data `active`; also `Channel<X>ProfileANY`, `ChannelANY` and ONVIF `tns1:VideoSource/MotionAlarm` | D | [5] |
| Fault topic `tns1:Device/tnsaxis:HardwareFailure/RadarFailure`, data `disruption`, `reason` (no data, interference, tampering) | D | [5] |
| The declared alarm has no source item | D | [5] |
| Whether the JSON then omits `message.source` | A | |
| `message.source` is optional in WebSocket events | D | [9] |
| A new event stream first replays the current state of every stateful event | D | [10] |
| Objects: RTSP ONVIF XML, producer `RadarMotionTracker`, URL `media.amp?video=0&audio=0&analytics=polygon` | D | [5][11] |
| Each object: id, class (human, vehicle, unknown), position in the image, distance and azimuth from the radar, speed in m/s, direction | D | [5][7] |
| Latitude and longitude appear only when the device's position and heading are set | D | [7] |
| The radar tracker lists RTSP as its only output. MQTT `com.axis.scene.*` topics come from other modules | D | [11][12] |
| D2110-VE refreshes at 10 Hz | D | [8] |
| One metadata frame is sent per refresh | A | |
| Built-in autotracking lets one radar steer one PTZ camera | D | [13] |

Account level (D): Viewer for RTSP; Operator for full device information,
profile and lanes; Administrator for scenario configuration and all MQTT client
and event publication calls [5][14][15]. Radar profiles need firmware 10.11 or
later [13].

### The two D2110-VE profiles

| | Area monitoring | Road monitoring |
| --- | --- | --- |
| Meant for | people and slow vehicles | vehicles |
| Top speed | 55 km/h | 105 km/h |
| Range | 60 m person, 85 m vehicle | 25-70 m at 60 km/h, 30-60 m at 105 km/h |
| Speed accuracy | +/- 2 km/h | +/- 2 km/h |
| Extra setup | scenarios | scenarios and lanes |

Both report the same alarm topics and object fields (D: the documentation makes
no distinction; whether road monitoring ever reports a person is A). The profile
is chosen on the radar. ServiceRadar does not change it.

### What the code does today

- The plugin builds one camera descriptor from serial, model and stream
  profiles. It never reads image sources, so a radar becomes device type
  `camera`, vendor `axis`, with its real model name. Missing endpoints do not
  stop inventory.
- With no stream profile configured, the plugin offers one H.264 profile, which
  suits a radar. The live relay needs H.264; a profile set to H.265 is refused.
- Unknown topics are kept: message `AXIS event: <topic>`, payload in `unmapped`.
- WebSocket mode is a short sample, not a listener: at most 4 events and 8 reads
  per run, and `collect_events` is off by default. Since the device replays all
  states on connect, an unfiltered run can spend its 4 events on replay.
- MQTT mode is live. `AxisMqttEvents` drops a payload without a `source` object
  and does not know the key `disruption`, so a cleared radar fault rates High.
- Plugin permissions as shipped allow private address ranges and host names, not
  public IP literals, on ports 80, 443, 554, 8080, 8443 and 8554.

## Goals / Non-Goals

- Goals: a loaned radar appears as a radar, with its live view on `/cameras`,
  its alarms within seconds, and a demo dashboard beside a camera.
- Non-goals: changing radar settings (profile, scenarios, sensitivity,
  transmission); drawing scenarios in ServiceRadar; storing tracks in phases 1-4;
  installing apps on the device.

## Decisions

### D1. Extend the AXIS plugin

Everything the first phases need is VAPIX that the plugin already speaks. A
second plugin would duplicate digest login, fleet polling, MQTT setup and
credential rules, and two plugins could claim the same device. A radar-video
fusion camera is both kinds in one box, which a split could not describe.

### D2. A radar is a camera source with `sensor_kind: radar`

`camera_sources` gains a nullable `sensor_kind` (`camera` or `radar`; null reads
as camera). An unknown value leaves the stored one, as `ptz_capabilities` does.

- The plugin already fetches API discovery. Only when that lists a radar API does
  it make one more `param.cgi` read of `Properties.Radar` and `ImageSource`.
- All image sources are radar: `radar`. A mix: the camera stays `camera`. A camera
  that only borrows a paired radar also stays `camera`. If the read fails, the
  kind is left out rather than guessed.
- The device keeps type `camera` (id 7). Device claiming, credential matching and
  camera permissions depend on it. Lists show Radar from `sensor_kind`.
- Recording rules can leave radars out of visual indexing with
  `!sensor_kind:radar`; a drawn radar view has nothing for it to find.

A new device type and page would need its own relay, wall, grant and recording
paths for the same H.264 stream.

### D3. Events: MQTT first, WebSocket as the fallback

MQTT push is the only path that is live today, and it already goes
device -> NATS JetStream -> EventWriter -> StarRocks, or CNPG without StarRocks.

- Subscribe to `tnsaxis:RadarSource//.` and the radar fault topic. The published
  MQTT examples use the prefixes `axis:` and `onvif:`, the WebSocket ones
  `tnsaxis:` and `tns1:`; the check records which each API accepts.
- Core treats a missing `source` as an empty object. A `source` that is present
  but not an object is still refused.
- `disruption` joins the keys that say whether an event is active.
- One alarm can arrive as the scenario, ProfileANY and ChannelANY topics. All are
  stored. The demo query selects the scenario topic.
- When no topic filter is set and the device is a radar, WebSocket mode uses the
  two radar filters, so replayed camera states cannot fill the sample.

The broker must be reachable from the radar. The MQTT listener is off by default
in the chart; turning it on for a deployment uses settings that already exist.
If the loan unit cannot reach a broker, the demo uses WebSocket polling and
short alarms can be missed. A long-lived WebSocket listener in the agent would
close that gap and is not proposed until a real site needs it.

Scenario names are not in the documented event. The table shows the scenario
number. Reading names needs an Administrator account, so it is left out.

### D4. Tracks are not needed for the demo

The radar's own video already shows moving objects, trails and the reference
map, live. Storing tracks adds a new telemetry type with a real volume:

| | Per second | Per day |
| --- | --- | --- |
| 5 objects at 10 Hz | 50 | 4.3 million |
| 50 objects at 10 Hz (upper bound) | 500 | 43 million |
| 5 objects reduced to 1 Hz | 5 | 432,000 |
| 5 objects in view, one row per finished track of 20 s | 0.25 | 21,600 |

50 is the example object limit in the radar properties API [4], not a D2110-VE
figure. When tracks are approved:

- The agent reads the RTSP metadata track, reusing its RTSP client. MQTT is not a
  documented track source for a standalone radar.
- It keeps 10 Hz data on the edge. It sends one summary per finished track and,
  if switched on, positions at 1 Hz, through the durable edge spool to a
  JetStream subject. EventWriter stores them in StarRocks when enabled, else
  CNPG. Nothing writes to a database directly.

### D5. Privacy and retention of tracks

A track has no face or name but shows where someone went and when. Track storage
is off by default per radar, kept 30 days by default, and set in the product
(CNPG), not in Helm. Reading needs the same permission and device group grant as
viewing that radar. Alarm events follow normal event retention.

### D6. Speed without the camera app

Yes, it can come from the radar's own data, in two steps:

- **On the picture, no code.** From AXIS OS 12.11 the radar has a built-in speed
  overlay and statistics; AXIS recommends them over AXIS Speed Monitor [16]. The
  overlay is part of the radar video, so it shows in ServiceRadar once enabled on
  the device. Whether the D2110-VE offers it in the relayed stream is A.
- **As numbers, later.** Each object in the metadata stream carries its speed
  [5]. `getLanes` gives lane shapes in road monitoring [5]. With D4's reader, the
  agent matches position to lane and adds lane, minimum, average and maximum
  speed to the track summary. Count and average over any window are then queries;
  current speed is the latest 1 Hz sample.

The app's own overlay offers fastest current speed, and count and average over
15 minutes, per scenario rather than per lane [16]. Its MQTT message per finished
track is a fallback, but needs the app installed. The built-in statistics need an
SD card and no API for reading them was found, so they are not a source.

### D7. Radar-steered PTZ comes after PTZ control

- The radar's built-in autotracking needs nothing from ServiceRadar and stays
  under the device's control, as `add-camera-ptz-control` D6 says for cameras.
  Two controllers on one camera fight, so a camera is steered by one of them.
- The first ServiceRadar step is small: a scenario alarm sends a chosen camera to
  a named preset. It uses the preset call, session, permission and audit of
  `add-camera-ptz-control` and cannot start before that ships. A person holding
  the camera always wins.
- Following an object needs tracks (D4) and a move-to-position command, which
  `add-camera-ptz-control` does not have. That is a separate change.
- The plugin never calls `getCameraConnection`: it exposes the login the radar
  holds for the PTZ camera [17].

### D8. The demo dashboard is an authored dashboard

| Part | Today | Missing |
| --- | --- | --- |
| Camera panel | `camera_grid`, on an unmerged branch | merge |
| Radar panel | the same panel with the radar pinned | nothing more |
| Live events | `table` panel over `in:events` | it loads once |

Panels store `refresh_interval_seconds` and show it as a badge, but nothing acts
on it. This change adds the timer: at least 5 seconds, only while the dashboard
is open and the browser tab is visible, and never two loads of a panel at once.
The demo uses 5 seconds.

Dashboard packages already receive events live (`events.subscribe`) and can show
cameras, so a package would work today. It needs code, signing and publishing,
and the point of the demo is that a dashboard is easy to build.

## Risks / Trade-offs

- **Internet access.** The built stream address is plain RTSP. Use a VPN or an
  agent beside the radar, not open ports.
- **Empty scene.** A radar shows only moving objects. The loan site must have
  people or vehicles moving.
- **Fusion cameras.** Their second channel (`camera=2`) is not offered by the
  default profile. If the loan unit is one, add a stream profile on the device;
  whether that profile can name the channel is A. Support is a later task.

## Migration Plan

One nullable column. Upgrade core before the plugin; an older core ignores the
new descriptor field. Rolling back the plugin leaves the stored kind in place.

## Open Questions

- Confirm the model and whether the radar can reach a broker (phase 0).
- Track retention of 30 days and whether to build tracks at all (after the demo).

## Sources

Read December 2026.

1. https://developer.axis.com/vapix/radar/
2. https://developer.axis.com/vapix/radar/radar-image/
3. https://developer.axis.com/analytics/radar/how-to-guides/radar-video-fusion/
4. https://developer.axis.com/vapix/radar/radar-properties/
5. https://developer.axis.com/vapix/radar/radar-configuration/
6. https://help.axis.com/en-us/axis-d2110-ve-security-radar
7. https://developer.axis.com/analytics/radar/how-to-guides/radar/
8. https://www.axis.com/products/axis-d2110-ve-security-radar (datasheet)
9. https://developer.axis.com/vapix/network-video/event-streaming-over-websocket/
10. https://developer.axis.com/vapix/network-video/event-data-streaming/
11. https://developer.axis.com/analytics/axis-scene-metadata/reference/modules/radar-motion-tracker/
12. https://developer.axis.com/analytics/axis-scene-metadata/reference/data-sources/
13. https://help.axis.com/download/um_d2110_ve_security_radar_t10145149_2607.pdf
14. https://developer.axis.com/vapix/network-video/mqtt-client-api/ and .../mqtt-event-bridge/
15. https://developer.axis.com/vapix/network-video/video-streaming/ and .../basic-device-information/
16. https://help.axis.com/en-us/axis-speed-monitor
17. https://developer.axis.com/vapix/radar/radar-autotracking/
