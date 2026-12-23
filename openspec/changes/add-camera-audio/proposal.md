# Change: Camera sound: listen, talk and record

## Why

Many cameras have a microphone and some, such as doorbells, have a speaker.
ServiceRadar relays, plays and records video only. An operator who sees someone
at a door can neither hear them nor answer without opening the vendor's app.

## What Changes

- **Capability.** The UniFi Protect, AXIS and ONVIF plugins report whether a
  camera has a microphone and a speaker. The speaker button and the talk button
  appear only where that hardware exists.
- **Off by default.** Listening, talking and recording sound are three switches
  per camera, all off. Recording sound needs consent in many places, so it is
  never implied by recording video. The switches are product settings in CNPG.
- **Listen live.** The agent sends the camera's audio track on the existing
  relay. Core converts it to Opus once per relay and adds it to the WebRTC
  stream of viewers who ask for it. One tile at a time is unmuted.
- **Talk (intercom).** Press and hold to speak through the camera's speaker. One
  talker per camera, with the name shown to others. The browser microphone goes
  to core over WebRTC, then to the agent on the control stream, then to the
  camera. UniFi Protect first, then ONVIF and RTSP cameras with a back channel.
- **Record sound (deferred).** The design stores sound beside the video as its own
  blocks, with playback and export. It is not approved for building yet: the owner
  decides after live listening and talk are in use.
- **Permissions.** New `devices.cameras.audio.listen` and
  `devices.cameras.audio.talk`, separate from viewing and from each other, and
  grantable per device group. Administrators only at first.
- **Audit.** An append-only record of who listened, who talked to which camera
  and when, refusals, and changes to the switches. Never the sound itself.
  Reading it needs `settings.audit.view`.
- **Browser microphone policy.** The site-wide `Permissions-Policy` header changes
  from denying the microphone to allowing it for ServiceRadar's own origin only.
  Camera, geolocation and payment stay denied, and the browser still asks the
  person before any page gets the microphone.

The owner approved this proposal on 2026-12-22, including the microphone policy.
The decisions are recorded in `design.md`.

By vendor:

| | Listen | Talk | Source for talk |
| --- | --- | --- | --- |
| UniFi Protect | RTSP audio track | yes | public Protect API v7.4.99 |
| ONVIF, generic RTSP | RTSP audio track | where the camera offers a back channel | ONVIF Streaming Specification |
| AXIS | RTSP audio track | back channel if it works on hardware, else VAPIX | public VAPIX docs |

## Impact

- Affected specs: new `camera-audio`; added requirements in
  `unifi-protect-camera-plugin` and `axis-camera-plugin`; modified requirement
  "Hardened response headers" in `platform-security`.
- Affected code:
  - Agent: `camera_relay_rtsp.go`, `camera_relay.go`, new talk session files.
  - Plugins: `unifi-protect`, `axis`, `onvif`.
  - Proto: two control stream messages for talk. No change to `MediaChunk`.
  - Gateway: forward talk frames. Core: `Camera.Source`,
    `Camera.InventoryIngestor`, new audio settings, audit and talk modules,
    `edge/agent_command_bus.ex`, the RBAC catalog and scopable keys.
  - Core-elx: `camera_media_session.ex`, `camera_relay/*`, later
    `camera_recording/*`.
  - Web-NG: `/cameras`, the camera workspace, `assets/js/lib/camera_relay/*`,
    `plugs/security_headers.ex`.
- Related pending changes:
  - `add-camera-ptz-control`: talk reuses its session, hold and audit shape.
    Its proto field numbers come first.
  - `add-device-group-grants`: phase 1 adds two keys to its scopable list in the
    same PR, as the PTZ change does.
  - `add-vms-storage-playback-engine`: this change supplies the audio part of its
    tasks 0.4 and 2.4. HEVC and clip search stay there.
  - `fix/camera-webrtc-pacing` (PR #7660): adds `RTPPacer`, which spreads a video
    frame's packets. It merged to `staging` after this branch was cut. Phase 3
    starts from a `staging` that has it, because sound must bypass the pacer.
  - `harden-remote-access-security`: no pending change modifies "Hardened response
    headers", but this one's `edge-architecture` scenario "Browser surface mirrors
    backend policy" wants the microphone denied in the header of desktop
    sessions. Task 7.1 amends it: the header can no longer say that, so the
    desktop client must never request the microphone instead.
  - `add-camera-walls-and-dashboard-catalog`: lists audio as a non-goal and stays
    unchanged.
- Older agents and plugins keep working with video only.
