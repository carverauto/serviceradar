## Context

Labels: **D** = stated in public AXIS documentation, **S** = seen on the loan
unit, **A** = assumed, to be settled by the hardware check (tasks, phase 0).

### AXIS facts

| Fact | | Source |
| --- | --- | --- |
| Radars use VAPIX; device information, event, MQTT and RTSP APIs are the camera ones | D | [1] |
| `basicdeviceinfo.cgi` returns `ProdType` `Security Radar`, also without a login. Other AXIS radar models do the same | S; A for others | |
| Configuration: `radar/control.cgi` (scenarios), `radar/radaranalytics.cgi` (profile, lanes, sensitivity, mounting) | D | [5] |
| The radar draws its view as an ordinary video stream: grid, tracks, trails, optional reference map. H.264, H.265 or MJPEG, 640x360 to 1920x1080, up to 10 fps | D | [2][6][7][8] |
| Alarm topic `tnsaxis:RadarSource/MotionAlarm/Channel<X>Profile<Y>`, stateful, data `active`; also `Channel<X>ProfileANY`, `ChannelANY` and ONVIF `tns1:VideoSource/MotionAlarm` | D | [5] |
| Fault topic `tns1:Device/tnsaxis:HardwareFailure/RadarFailure`, data `disruption`, `reason` (no data, interference, tampering) | D | [5] |
| The declared alarm has no source item, and `message.source` is optional in WebSocket events. The alarm's JSON omits it | D; A for the alarm | [5][9] |
| A new event stream first replays the current state of every stateful event | D | [10] |
| Objects: RTSP ONVIF XML, producer `RadarMotionTracker`, URL `media.amp?video=0&audio=0&analytics=polygon` | D | [5][11] |
| Each object: id, class (human, vehicle, unknown), position in the image, distance and azimuth from the radar, speed in m/s, direction; latitude and longitude only when the device's position and heading are set | D | [5][7] |
| The radar tracker lists RTSP as its only output. `com.axis.scene.*` topics (MQTT, and the Device Data Hub WebSocket from AXIS OS 12.11) come from other modules | D | [3][4][11][12] |
| `/vapix/ws-data-stream` documents one source, `events`; no object data. The Data Hub on a D2110-VE offers no object topic either | D; A for the Data Hub | [9] |
| D2110-VE refreshes at 10 Hz, with one metadata frame per refresh | D; A for the frame rate | [8] |

Account level (D): Viewer for RTSP; Operator for full device information,
profile and lanes; Administrator for scenario configuration and all MQTT client
and event publication calls [5][14][15].

### The two D2110-VE profiles

| | Area monitoring | Road monitoring |
| --- | --- | --- |
| Meant for | people and slow vehicles | vehicles |
| Top speed | 55 km/h | 105 km/h |
| Range | 60 m person, 85 m vehicle | 25-70 m at 60 km/h, 30-60 m at 105 km/h |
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
- `ProdType` is already copied into the plugin's `device_info`. Nothing uses it.
- WebSocket mode is a short sample, not a listener: at most 4 events per run, at
  best every 10 seconds, and `collect_events` is off by default. The device
  replays every state on connect, and one scenario alone has three alarm topics,
  so a run can report only replayed states. A short alarm is missed.
- MQTT mode is live. `AxisMqttEvents` drops a payload without a `source` object
  and does not know the key `disruption`, so a cleared radar fault rates High.
- Plugin permissions as shipped allow private address ranges and host names, not
  public IP literals, on ports 80, 443, 554, 8080, 8443 and 8554.

## Goals / Non-Goals

- Goals: a loaned radar appears as a radar, with its live view on `/cameras`,
  its alarms within seconds whether or not it may connect out, and a demo
  dashboard beside a camera.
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

- `ProdType` equal to `Security Radar`, ignoring case, gives `radar`. Any other
  value gives `camera`. An empty value is left out rather than guessed. The plugin
  already has the field, so this costs no request and no higher account role.
- A radar-video fusion camera and a camera paired with a radar are expected to
  report a camera type and stay `camera` (A).
- A radar with another `ProdType` shows as a camera until its value is added.
- The device keeps type `camera` (id 7). Device claiming, credential matching and
  camera permissions depend on it. Lists show Radar from `sensor_kind`.
- Recording rules can skip visual indexing of radars with `!sensor_kind:radar`.

### D3. Events: push where allowed, a live pull listener where not

Some networks, the loan site among them, let nothing out of the device. MQTT push
cannot work there, and polling misses short alarms. So:

| Site | Path | State |
| --- | --- | --- |
| Radar can reach a broker | MQTT push | works, with the fixes below |
| It cannot | agent holds `/vapix/ws-data-stream` open | new, phase 3 |
| Neither set up | WebSocket sample per poll | not live |

**Fixes for all paths (phase 2).**

- Subscribe to `tnsaxis:RadarSource//.` and the radar fault topic. MQTT examples
  use the prefixes `axis:` and `onvif:`, WebSocket ones `tnsaxis:` and `tns1:`.
- Core treats a missing `source` as an empty object. A `source` that is present
  but not an object is still refused.
- `disruption` joins the keys that say whether an event is active.
- One alarm can arrive as the scenario, ProfileANY and ChannelANY topics. All are
  stored. The demo query selects the scenario topic.

**The listener (phase 3).** A new `event_mode`, `listen_websocket`, runs one long
connection per device from the agent, off by default.

- It uses HTTPS, digest login, the topic filters and the JSON payload the plugin
  already knows.
- The agent holds the connections, and AXIS code stays in the plugin. The plugin
  does not run for as long as a connection does. The agent calls its
  `listen_camera_events` entrypoint for short runs: `plan` names the devices,
  `connect` answers a login challenge and gives the subscription, `events` reads
  a batch of messages. What the plugin has to remember about a device, such as the
  last value of each state, it returns to the agent as an opaque note.
- A long-running entrypoint per device, as `axis-camera-stream` has, was rejected.
  A WebAssembly instance reserves megabytes, so a thousand devices would need
  gigabytes on one agent. A held connection costs two goroutines, its buffers and
  the note: an estimated 30 to 60 KB, not measured.
- Listener runs take no shared plugin slot, so a slow poll does not hold up an
  alarm and an unreachable device does not use up the time of another.
- Events leave by the plugin event path in use today, so through JetStream first.
- The first connection sends only states that are active. A reconnect sends only
  states that changed, so replay adds no false alarms. An event's id is made of the
  camera and the message, so sending a state again does not store it again.
- Core decides severity and active or cleared for MQTT and WebSocket events with
  one rule. The plugin reads the same state keys; both are tested against one
  file of cases.
- It reconnects with growing delays and reports when it is not connected. The
  device keeps no backlog: alarms that start and end during a gap are lost.

RTSP can carry events and tracks on one connection (`event=on`). It is not used for
events: it is XML, needs a second parser, and the built address is unencrypted.

The documented event has a scenario number, not its name. Reading names needs an
Administrator account, so the table shows the number.

### D4. Tracks are not needed for the demo

The radar's own video already shows moving objects, trails and the reference
map, live. Storing tracks adds a new telemetry type with a real volume:

| | Per second | Per day |
| --- | --- | --- |
| 5 objects at 10 Hz | 50 | 4.3 million |
| 5 objects in view, one row per finished track of 20 s | 0.25 | 21,600 |

When tracks are approved:

- The agent reads the RTSP metadata track, reusing its RTSP client. On a D2110-VE
  that is the only documented carrier of tracks; both WebSocket APIs and MQTT are not.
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

The app's overlay works per scenario, not per lane [16]. The built-in statistics
need an SD card and no API for reading them was found, so they are not a source.

### D7. Radar-steered PTZ comes after PTZ control

- The radar's built-in autotracking needs nothing from ServiceRadar and stays
  under the device's control [13], as `add-camera-ptz-control` D6 says for cameras.
  A camera is steered by one controller only.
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
| Camera panel | `camera_grid` | nothing more |
| Radar panel | the same panel with the radar pinned | nothing more |
| Live events | `table` panel over `in:events` | it loads once |

Panels store `refresh_interval_seconds`, but nothing acts on it. This change adds
the timer: at least 5 seconds, only while the dashboard is open and its tab is
visible, never two loads of a panel at once. The demo uses 5 seconds.

A dashboard package gets events live today, but needs code, signing and
publishing. The point of the demo is that a dashboard is easy to build.

### D9. What a replayed recording proves

The loan radar is indoors and plays a recording from AXIS. How is not published,
so this is A until the check: the recording replaces the sensor; radar view,
alarms and object metadata all follow it with the current device time; it loops.
Repeating alarms are good for counting missed events, not for judging detection.
No camera sees the same scene, so the demo cannot show one person in both.

## Risks / Trade-offs

- **Internet access.** The built stream address is plain RTSP. Use a VPN or an
  agent beside the radar, not open ports.
- **Short loan.** Code from phases 1 to 4 will not be ready in time. The check
  records shapes and rates, so tests can use invented equivalents later.
- **Listener load.** One connection per device is new for a large fleet. It is
  opt-in per rule, and MQTT stays the choice for thousands of cameras.

## Migration Plan

One nullable column. Upgrade core and agent before the plugin; an older core
ignores the new descriptor field. Rolling back the plugin leaves the stored kind in place.

## Open Questions

- Track retention of 30 days and whether to build tracks at all (after the demo).

## Sources

Read December 2026.

1. https://developer.axis.com/vapix/radar/
2. https://developer.axis.com/vapix/radar/radar-image/
3. https://developer.axis.com/vapix/device-data-hub/websocket/
4. https://developer.axis.com/vapix/device-data-hub/topics/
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
