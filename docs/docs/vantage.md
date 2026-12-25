---
id: vantage
title: ServiceRadar Vantage (VMS)
sidebar_label: ServiceRadar Vantage (VMS)
description: Edge-native IP camera VMS and private on-premises visual intelligence unified with ServiceRadar inventory, network observability, RBAC, and Solution Packs.
---

# ServiceRadar Vantage (VMS)

![ServiceRadar Vantage](/img/vantage-logo-light.png)

Conventional IP camera deployments split physical security video into a separate
appliance or cloud subscription, disconnected from switch ports, identity rules,
and operational telemetry. **ServiceRadar Vantage** brings edge-native Video
Management System (VMS) capabilities and private on-premises visual intelligence
directly into ServiceRadar. Cameras are first-class inventory assets alongside
routers, switches, and hosts, sharing unified credential management, SRQL
queries, OCSF alerting, and per-request Role-Based Access Control (RBAC).

| Surface | Route |
| --- | --- |
| Camera Fleet & Live Console | `/cameras` |
| Camera Events (VAPIX & MQTT) | `/observability/events` |
| Unified Timeline, Clips & Legal Holds | `/cameras/:camera_source_id/recordings` |
| Recording, Spool & Archive Settings | `/settings/recording` |
| Unified Credentials & Rules | `/settings/networks/credentials` |

## Overview and Open-Core Model

ServiceRadar follows an open-core model for video operations:

- **Open-Source Edge VMS (Included in ServiceRadar):** Edge-native IP camera
  discovery and onboarding, continuous local recording with outage buffering,
  S3-compatible object archiving, live WebRTC/WebSocket playback, precision
  timeline scrubbing, detection zones, legal holds, and RBAC audit trails.
- **ServiceRadar Vantage (Commercial Addon):** Private on-premises visual
  intelligence deployed alongside your ServiceRadar cluster. Vantage adds smart
  event classification, automated scene indexing, and plain-English natural
  language video search -- all running locally with **zero cloud video egress**.

Every subsystem enforces three core operational principles:

1. **Plane isolation by default.** Media capture, continuous recording, AI
   indexing, and operator playback run in isolated planes. An AI addon restart
   or workload spike never interrupts continuous recording or live viewing.
2. **100% private on-premises execution.** Visual analysis and plain-English
   search run entirely inside your own infrastructure. No video frames,
   thumbnails, or search prompts ever leave your site.
3. **Zero-trust credentials and auditability.** Camera credentials remain
   encrypted in ServiceRadar's unified credential store and are brokered to edge
   agents via scoped rules. Live viewing, historical playback, and legal holds
   are governed by separate RBAC permissions with full access auditing.

![ServiceRadar Vantage four-strata architecture: Edge Cameras, Recording and Archiving, Private Vantage AI Addon, and Control Plane](/img/vantage-architecture-strata.svg)

*Figure 1 -- High-level Vantage architecture from edge cameras and continuous recording to the private Vantage AI addon and ServiceRadar web console.*

## Camera Onboarding and Recording Policies

Cameras connect through ServiceRadar edge agents over mutually authenticated
TLS (mTLS), keeping camera VLANs isolated from the control plane:

- **Stream Profiles:** Onboard cameras via standard **RTSP/RTSPS**, **ONVIF**,
  **UniFi Protect**, or **Axis** plugins using brokered credentials configured
  in `/settings/networks/credentials`. See [UniFi Protect](./unifi-protect.md)
  and [Credential Management](./credentials.md).
- **Continuous Recording with Outage Buffering:** Local edge NVR storage writes
  crash-safe recording segments continuously so transient network outages or
  control-plane maintenance do not drop footage.
- **Local Retention and S3-Compatible Archiving:** Configure local storage
  retention policies and long-term S3-compatible object archiving in
  `/settings/recording`. Archived media is verified on readback before local
  storage capacity is reclaimed. See [Camera Recording & NVR](./camera-recording.md).
- **Live and Recorded Playback:** Watch [live video over WebSocket and
  WebRTC](./webrtc-turn-relay.md) on `/cameras` and scrub recorded history on
  the unified timeline at `/cameras/:camera_source_id/recordings`.
  For H.264 over RTSP, new viewers and recording blocks can start at the next
  IDR keyframe even when the camera sends its decoder settings only during
  session setup.
- **Network Correlation:** Every camera source links to its underlying
  ServiceRadar inventory device so PoE switch port health, link flaps, and
  recording gaps appear in one operational view.

| Capability | Operator Guarantee |
| --- | --- |
| **Crash-safe local recording** | Continuous segments are sealed durably on local storage before archiving or indexing. |
| **Readback-verified S3 archive** | Archived objects are verified before local retention policies reclaim disk space. |
| **Outage resilience** | Local recording continues uninterrupted if upstream connectivity or AI services restart. |
| **Timeline provenance** | Coverage bands clearly distinguish local, archived, pending-archive, gap, and retention-deleted spans. |

## Opening live cameras

On `/cameras` and the single-camera page, the camera name appears while the
relay opens. If a [snapshot](./camera-recording.md#camera-snapshots) is
available, check the **Still from** timestamp to see how old the image is.

If a snapshot is pending, the viewer retries a few times. Without a still,
you see the camera name and opening status while you wait. Once live video
plays, it replaces the still and timestamp, and snapshot requests stop.
If a relay ends or is refused for a passing reason (such as an offline agent or
capacity limit), the tile keeps its last picture (or still) under a
reconnecting status and retries automatically, and at once when the agent
reconnects. Cameras reported as `offline`, `unavailable`, or `disabled` fail
immediately with HTTP 409 (`camera_unavailable`) before a relay is reserved or
an agent command is dispatched; `available`, `online`, `degraded`, and unknown
cameras still attempt to open. Neither unavailable-camera refusals nor permanent
failures (such as rejected credentials, a removed camera, or an unsupported
setup) are retried, and both show the error over the still when one is
available.
Changing video quality on `/cameras` fetches the stills again.

Select a camera's picture or name on `/cameras` to open its page with live
video playing. While video plays there, use the full screen button in the
corner of the picture, or click the video (or focus it and press Space or
Enter) to pause and resume the live picture. A small paused badge appears in
the bottom-left corner while frozen (at the top in full screen), and live
metadata overlay pills stay on screen until you resume. If the relay is
interrupted while paused, the pause ends (and cannot be re-engaged while
reconnecting) so the recovered stream plays live without stale overlay pills.
Picking another camera from the list beside the video keeps you on live video.

**Full screen** on `/cameras` hides everything except the cameras and their
names, for a wall display. Press Esc to leave. Choose the number of cameras
first. iPhone browsers cannot show a page full screen, so the button is hidden
there.

## Camera events and event ingestion status

Camera events from VAPIX WebSocket (`log_name:vapix_events`, sampled or live)
and native NATS MQTT push (`log_name:mqtt_events`) are stored in the unified
OCSF event stream without requiring operators to memorize SRQL syntax:

- **Fleet-wide camera events:** Select **Camera Events** in the `/cameras`
  toolbar, or open `/observability/events` and use the **Camera Events**,
  **Axis VAPIX**, and **Axis MQTT** quick-filter chips alongside the `1h`,
  `24h`, and `7d` time-window controls.
- **Per-camera events and mode badge:** On `/cameras/:camera_source_id`, select
  **Events** to open `/observability/events` filtered to that camera's
  `device_uid`. When the camera plugin reports event-ingestion metadata, a
  status badge next to the camera title shows its active mode (`MQTT Connected`,
  `MQTT Disconnected`, `MQTT Unsupported`, `MQTT Push`, `VAPIX WebSocket`,
  `Live Events`, `Live Events Connecting`, `Live Events Disconnected`, or
  `Events Disabled`).
- **SRQL queries:** See the [SRQL Cookbook camera recipes](./srql-cookbook.md#camera-inventory-and-camera-events)
  for custom event filters and alert rules.

## Moving a camera

On a camera's live page, a camera that can pan, tilt, zoom or use presets shows
its controls below the video. In full screen they lie on top of the picture, in
the lower left corner. You need the
[**Move cameras**](./rbac-and-roles.md) permission and live view for that
camera; without the permission the controls are disabled. Recorded playback has none.

Drag the round stick to move the camera and the lever beside it to zoom. The
further you push, the faster it goes; let go and it stops.

You can also use the keyboard anywhere on the page, except while you type in a
field: `W`, `A`, `S` and `D` move, `E` zooms in and `Q` zooms out. Hold Shift for
full speed. After you click the controls, the arrow keys, `+`, `-` and `H` (home)
work too. Esc stops the camera.

You can also use a USB joystick or a game controller. Connect it, open the
camera's live page and press any button; its name appears below the controls. The
stick moves the camera. Twist a joystick to zoom; on a game controller use the
right stick or the triggers. The first buttons go to the camera's first presets,
and Menu on a game controller goes home. The camera follows the joystick only
while the page is in front.

Your first move takes control. Others then see your name and wait until you
choose **Release**, leave the page, or do nothing for 15 seconds.

The camera's presets are listed a moment after the page opens. Choose one to take
control and go there. A preset renamed on the camera shows its new name after
about ten minutes, or when you open the page again later. If you see **Take
control to see presets** instead, choose it; the agent is an older version or
the camera has not answered yet.

The camera also stops when the browser window loses focus, or about a second
after your connection drops. **The camera may still be moving** means it has not
confirmed the stop; its agent keeps trying. When the controls are disabled, the
text beside them says why, for example that the agent is offline or must be
upgraded.

## Missing and removed cameras

On `/cameras`, choose **Remove camera** on an open tile to remove the
camera from live views while keeping its device in inventory. To see when
and why a camera was removed or to select **Restore**, open **Settings >
Recording & Storage** and choose **Removed cameras and their recordings**
(`/cameras/removed`). The list includes cameras covered by your
[live](./rbac-and-roles.md#live-camera-video) or
[playback](./rbac-and-roles.md#recording-metadata-and-footage) access.
Only cameras with playback access show a recordings link. Removing or
restoring a camera requires `devices.delete`, and **Restore** appears only
for cameras you have live access to.
If the device is still deleted, restore it first. The **Still reported by
vendor** badge means the vendor reported the camera again after removal
and the camera remains removed.

The **Camera Operations** card counts all cameras you can see across the
fleet, including **Missing** cameras as offline. It excludes removed cameras.
What brings a camera back depends on why it disappeared.

- **Operator removal.** Only an explicit camera restore brings it back.
  Vendor reports and device restores leave it removed.
- **Device deletion.** Deleting a device, including automatic cleanup,
  retires its cameras. An operator restoring the device brings back cameras
  retired for this reason. Automatic rediscovery does not. Merging devices
  does not retire cameras.
- **Vendor omission.** A complete inventory that names at least one camera
  marks omitted cameras from the same assignment **Missing**. A later
  complete, nonempty inventory that still omits a camera after the grace
  period retires it. A new report clears the missing state or reverses
  vendor removal. To change the 24-hour default, set
  `camera_missing_grace_hours` through `PATCH /api/v2/device-cleanup-settings/{id}`.

Removal stops continuous recording and closes live relays. Opening a new
relay returns HTTP 409 (`camera_retired`). An old live link shows a removal
notice. With recording access, you can still play retained footage from
the removed cameras page and find it in semantic search results marked **Removed**.
[Recording retention and holds](./camera-recording.md) still apply. The
camera stays in the removed list even after its last recording expires.

## Smart Alerts and Detection Zones

The investigation console at `/cameras/:camera_source_id/recordings` pairs live
viewing with noise-reduced event triage and precision scrubbing:

- **Detection Zones (Focus and Ignore Regions):** Paint **Focus** and **Ignore**
  zones on a snapshot to mask busy roads, swaying foliage, or neighboring
  property. Zones stay editable until inventory reports pan and tilt, zoom,
  or presets. Even a zoom-only or presets-only camera can change the view,
  so the workspace disables zone editing while the camera is marked **PTZ**.
  Inventory refreshes preserve your last saved selection, including a cleared
  grid. They cannot recover zones lost before the upgrade.
- **Reduced False Alerts:** Vantage suppresses repetitive alerts from stationary
  objects -- such as parked vehicles sitting in a driveway or lot -- while still
  triggering promptly when a vehicle arrives, moves, or departs.
- **Tiered Smart and Basic Event Rail:** Events are organized into **Smart**
  (`Person`, `Vehicle`, `Animal`, `Package`, `Custom SDK`) and **Basic**
  (`Motion`, `Events`, `Recording`) rails so high-volume background motion never
  buries actionable security or safety events. Camera MQTT/VAPIX events and
  custom Vantage SDK detections automatically appear on both `/observability/events`
  and the camera recording timeline.
- **Noise Control for High-Traffic Cameras:** Burst coalescing merges rapid
  repeated events with the same source and label (within 15 s), resolution-aware
  clustering summarizes dense intervals into clickable zoom badges instead of
  stacking or dropping markers, and operators can mute noisy labels (such as
  `Person` on a busy lobby camera) or filter by source layer and minimum
  severity -- including saving per-camera timeline defaults without ever
  suppressing event ingestion or alerting.
- **Precision Timeline, Filmstrip, and Overlays:** Scrub across `15m`, `1h`,
  `6h`, `24h`, and `7d` windows with a synchronized thumbnail filmstrip,
  `+`/`-` zoom, and frame-synchronized playback overlays during play, pause, and
  frame-stepping.

## Private Plain-English Video Search (Vantage Commercial Addon)

With the commercial **ServiceRadar Vantage** addon enabled, operators can search
hours or days of recorded footage using plain natural language -- without
manually scrubbing timelines or uploading video to a third-party cloud.

On **Cameras**, the search box appears immediately with fleet-wide
[playback access](./rbac-and-roles.md#recording-metadata-and-footage).
If your playback access comes from device group grants, the box appears
once the page connects. Each search checks which cameras you can play back
before sending the query to Vantage.

Example operator queries:

- `"person walking a dog"`
- `"delivery truck at gate"`
- `"white van backing into loading bay"`
- `"person carrying a box near side entrance"`

Operators can narrow results by **camera**, **site**, **time range**, and
**detection category**, review ranked clip thumbnails and summaries, and click
any result to **jump straight to the exact matching timestamp** on the camera
timeline.

![Private visual search workflow from operator query through the private on-premises Vantage AI engine to verified clips and direct timeline jump](/img/vantage-private-visual-search.svg)

*Figure 2 -- End-to-end private visual search: queries and video stay 100% on-premises, returning RBAC-scoped clips with one-click timeline jump.*

Because the Vantage AI engine runs strictly inside your own cluster, sensitive
facility footage, employee activity, and incident search prompts never leave
your network boundary.

## Governance, Legal Holds, and RBAC

Use [device group grants](./rbac-and-roles.md#managing-device-groups-and-grants)
to scope live video and recorded playback independently. See
[Recording holds](./rbac-and-roles.md#recording-holds) for the additional
permissions needed to preserve footage.

- **Immutable Legal Holds (`RecordingHold`):** Pin matching camera time ranges
  across both local NVR storage and S3 archives. Held footage is protected from
  automated retention eviction until an authorized operator explicitly releases
  the hold.
- **Complete Access Audit Trail (`RecordingAccessAudit`):** Every historical
  playback request is recorded with operator identity, camera, and timestamp
  metadata to support compliance and chain-of-custody reviews.

## Deployment and Extensibility

### Deploying the Commercial Vantage Addon

The commercial **ServiceRadar Vantage** addon deploys alongside ServiceRadar
using Helm values, a licensed container registry pull secret, and your Vantage
license entitlement. Because it consumes sealed media through scoped,
short-lived read grants and runs in isolated cluster workloads, you can enable
or upgrade Vantage on an existing ServiceRadar deployment without reconfiguring
cameras or interrupting NVR recording.

Contact Carver Automation to obtain a commercial Vantage license and Helm addon
configuration guide.

### Building Custom Extensions with the ServiceRadar SDK

Organizations and partners can extend Vantage for vertical use cases -- such as
Automatic License Plate Recognition (ALPR), PPE compliance, safety checks, or
automated gate workflows -- and distribute them as ed25519-signed **Solution
Packs** (`pack_format_version: 1`). See [SDKs & Plugin Development](./sdks.md)
and [Solution Packs & Declarative Checks](./solution-packs.md).

![Vantage extensibility three progressive compute ramps converging into unified observations and signed Solution Packs](/img/vantage-sdk-three-ramps.svg)

*Figure 3 -- Three progressive extension ramps sharing one canonical observation contract, SRQL query entity, and signed `.srpack` distribution format.*

| Ramp | Execution Model | Best For |
| --- | --- | --- |
| **Ramp 1: Declarative Visual Pipelines** | Zero-code JSON pipeline definitions executed by the private Vantage AI addon. | Rapid prototyping, OCR/ALPR, PPE checks, and scene classification without maintaining a custom container. |
| **Ramp 2: External SDK Worker** | Out-of-process Rust or Python worker built with `serviceradar-sdk-vantage` using scoped media read grants and zero database credentials. | High-throughput or specialized custom analytics isolated across a process or network boundary. |
| **Ramp 3: WASM Action Bridge** | Sandboxed WebAssembly plugin (`serviceradar-sdk-go` / `serviceradar-sdk-rust`) consuming structured observations and OCSF events. | Deterministic watchlist matching, signed webhooks, ticket creation, and gate or relay automation. |

ServiceRadar ships an Apache-2.0 reference pack, `io.serviceradar.vantage-alpr`,
demonstrating how declarative pipelines, custom schemas, and OCSF alert rules
bundle into a single signed `.srpack` that can upgrade seamlessly from Ramp 1 to
a dedicated Ramp 2 worker without changing downstream queries or alerts.

### Publishing Custom Detections to the Camera Timeline (`camera_analysis_result.v1`)

Any custom detector built with `serviceradar-sdk-vantage` -- such as a warehouse
PPE compliance worker checking whether workers are wearing hard hats or safety
vests -- appears automatically on both `/observability/events` (queryable in
SRQL) and `/cameras/:camera_source_id/recordings` (timeline markers, horizontal
scrubber bars, optional bounding-box overlay, and clip cards) when it emits a
standard `camera_analysis_result.v1` payload. No custom UI code or per-detector
timeline registration is required.

Example synthetic PPE compliance detection payload for camera
`00000000-0000-4000-8000-000000000001` (`cam-warehouse-aisle-01`, `site-a`):

```json
{
  "schema": "camera_analysis_result.v1",
  "relay_session_id": "relay-session-01",
  "branch_id": "ppe-compliance-branch-1",
  "camera_source_id": "00000000-0000-4000-8000-000000000001",
  "camera_device_uid": "sr:synthetic-cam-warehouse-01",
  "worker_id": "ppe-compliance-worker-1",
  "observed_at": "2026-12-22T15:10:04Z",
  "detection": {
    "kind": "ppe_violation",
    "label": "PPE Missing: Hard Hat",
    "confidence": 0.94,
    "severity_id": 4,
    "bbox": [0.22, 0.14, 0.39, 0.61],
    "attributes": {
      "zone": "warehouse-aisle-3",
      "missing_items": ["hard_hat"],
      "pack": "io.example.warehouse-ppe"
    }
  }
}
```

When ingested by `AnalysisResultIngestor`, the detection is stored as an OCSF
event (`log_name: "camera.analysis.detection"`) with `device.uid`,
`metadata.camera_source_id`, `metadata.detection_kind`,
`metadata.detection_label`, `metadata.detection_confidence`, and optional
`unmapped.detection.bbox`. The camera timeline loads these events alongside
Visual AI detections, Axis/ONVIF MQTT events (`mqtt_events`), VAPIX events
(`vapix_events`), and other camera-attributed plugin events, projects them into
the **Custom SDK** (`custom_detection`) category, displays a direct **Inspect
event** link to `/events/:event_id`, and exposes the normalized label
(`ppe_missing_hard_hat`) in the interactive timeline label filter bar.

### Querying Camera Observations with SRQL (`in:camera_observations`)

Structured observations emitted by Vantage extensions are queryable through SRQL
and correlated with your network and device inventory:

| Use Case | SRQL Query |
| --- | --- |
| Recent ALPR reads on a gate camera | `in:camera_observations pipeline:"alpr" camera:"cam-north-gate-01" time:last_24h` |
| High-confidence reads across a site | `in:camera_observations site:"site-a" signal_type:"license_plate_read" confidence:>=0.90` |
| Exact synthetic plate lookup | `in:camera_observations pipeline:"vantage-alpr" plate_text:"ABC-1234" time:last_7d` |

Example synthetic observation payload for camera
`00000000-0000-0000-0000-000000000001` (`cam-north-gate-01`, `site-a`,
`192.0.2.10`):

```json
{
  "camera_source_id": "00000000-0000-0000-0000-000000000001",
  "camera_name": "cam-north-gate-01",
  "site": "site-a",
  "pipeline_slug": "vantage-alpr",
  "signal_type": "license_plate_read",
  "observed_at": "2026-11-24T14:32:10Z",
  "confidence": 0.94,
  "attributes": {
    "plate_text": "ABC-1234",
    "vehicle_class": "van",
    "direction": "inbound"
  }
}
```

## Related Pages

- [Camera Recording & NVR](./camera-recording.md) -- NVR spool topology, S3
  archive bindings, retention watermarks, legal holds, and timeline HTTP API.
- [UniFi Protect](./unifi-protect.md) -- configuring UniFi OS credentials,
  rules, and camera stream plugins.
- [WebRTC TURN Relay](./webrtc-turn-relay.md) -- configuring TURN relay for
  low-latency live WebRTC playback across NAT boundaries.
- [Solution Packs & Declarative Checks](./solution-packs.md) -- `.srpack`
  packaging, ed25519 signing, and GitOps promotion.
- [SDKs & Plugin Development](./sdks.md) -- overview of `serviceradar-sdk-go`,
  `serviceradar-sdk-rust`, `serviceradar-sdk-dashboard`, Solution Packs, and
  `serviceradar-sdk-vantage`.
- [Credential Management](./credentials.md) -- unified credentials and brokered
  access rules.
- [Roles & Permissions](./rbac-and-roles.md) -- camera live, playback, and
  legal hold RBAC permissions.
