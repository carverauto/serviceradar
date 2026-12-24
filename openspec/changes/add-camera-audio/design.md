## Context

What the code does today:

- The agent sets up one RTSP media, H.264, and ignores every other track
  (`go/pkg/agent/camera_relay_rtsp.go`).
- `MediaChunk` already carries `track_id`, `codec` and `payload_format`. The
  gateway forwards chunks unchanged. No consumer in core checks the track.
- **An audio chunk sent to today's core would end the recording.**
  `ServiceRadarRecording.Inbox` closes on any chunk that is not H.264. The
  recorders also treat a gap in chunk sequence numbers as lost video, and
  `AnnexBToNALU` would cut audio bytes into video units.
- One relay per camera and profile is shared by all viewers and the recorder.
- Live playback is WebRTC (`tracks: [:video]`), with WebCodecs and MSE over a
  websocket as the fallback. Both fallback players already skip any chunk whose
  track is not `video`.
- `Membrane.WebRTC.Sink` sends Opus audio only.
- The core-elx dependency closure already holds an Opus encoder and decoder, an
  FDK AAC decoder and encoder, and a resampler, through Boombox.
- `add-camera-ptz-control` defines a one-controller session, hold confirmations,
  an append-only audit and unpersisted frames on the agent control stream.

### Vendor facts

| Fact | Status |
| --- | --- |
| Protect: `POST /v1/cameras/{id}/talkback-session` returns `url`, `codec`, `samplingRate`, `bitsPerSample`; examples are an `rtp://` address with port 7004, `opus` or `aac`, 24000 or 22050, 16 | Documented [1] |
| Protect: `409` means another talkback session is in progress on the camera | Documented [1] |
| Protect: `featureFlags.hasMic`, `featureFlags.hasSpeaker` ("to support talkback") and `isMicEnabled` | Documented [1] |
| Protect: how to end a talkback session, how long it lasts unused, RTP payload type, packet length, channel count, any key permission beyond a valid API key | **Not documented**; phase 5 measures it |
| Protect: the RTP address is the camera itself, so the agent must reach the camera over UDP and not only the controller | Assumed from the example and a third-party client [2] |
| Protect: the RTSP stream has an Opus track at 48 kHz | Third-party source [2]; the public API does not say |
| AXIS: `Properties.Audio.Audio`, `.DuplexMode`, `.Format`, `.Decoder.Format`, `.Source.A#.Input` and `.Output` describe microphone, speaker and codecs | Documented [3] |
| AXIS: RTSP carries audio when `audio=1` is requested or the audio parameters are enabled | Documented [3] |
| AXIS: `POST /axis-cgi/audio/transmit.cgi` plays a continuous body, for example `audio/basic` (G.711 mu-law); one client at a time in full duplex; `503` when the maximum number of clients is connected | Documented [3] |
| AXIS: the account level `transmit.cgi` needs | The page does not state it |
| AXIS: the RTSP back channel works with the camera's normal RTSP account | Assumed |
| ONVIF: `Require: www.onvif.org/ver20/backchannel` on RTSP requests adds a `sendonly` audio media; a server without support refuses it | Documented [4] |
| `gortsplib` v5.7.1, already used by the agent, can request and write a back channel and reads and writes Opus, AAC and G.711 RTP | Verified in its source |

[1] https://developer.ui.com/protect/v7.4.99/openapi.json
[2] https://github.com/hjdhjd/homebridge-unifi-protect
[3] https://developer.axis.com/vapix/audio-systems/audio-api/
[4] https://www.onvif.org/specs/stream/ONVIF-Streaming-Spec.pdf

## Goals / Non-Goals

- Goals: hear a camera live; answer a visitor; know who listened and talked;
  sound never on without a decision; video never harmed by sound, apart from the
  short gap when an administrator changes a sound switch (D3).
- Non-Goals: open-microphone (hands-free) talk; talking to several cameras at
  once; standalone network speakers; doorbell ring notifications; transcription,
  sound detection and search; sound in dashboard packages; recording the
  operator's voice as its own track.

## Decisions

### D1. Plugins report the hardware; core stores it once

The descriptor gains an optional `audio` object, `{microphone, speaker}`, stored
in the nullable `camera_sources.audio_capabilities` map, with the rules
`ServiceRadar.Camera.PtzCapabilities` uses: a missing or malformed report leaves
the stored value, a report of two false values clears it.

- UniFi Protect: `hasMic` and `hasSpeaker` from the public API. `speaker` is
  reported only when the assignment has an API key, because talkback needs it.
- AXIS: `Properties.Audio`, in a request of its own, as the PTZ probe is.
- ONVIF: audio sources and audio outputs from the media service.
- Generic RTSP reports nothing, so an administrator may state on the camera's
  sound settings that it has a microphone.

A stored capability is about hardware. If the relay then finds no audio track
(microphone switched off on the camera), the player says "This camera is not
sending sound".

### D2. Three switches per camera, all off

New table `platform.camera_audio_settings`, one row per camera source:
`listen_enabled`, `talk_enabled`, `record_enabled`, `microphone_override`,
`updated_by`. No row means everything is off. Changing it needs
`settings.recording.manage`, which already governs what is captured from
cameras. The page says that recording sound may need consent. Nothing is
configured in Helm.

`record_enabled` appears only when phase 8 ships.

### D3. The agent sends audio only when core asks

- `camera.open_relay` gains `audio: true` when the camera's listening or sound
  recording is on and the agent advertises `camera_audio`. An older agent never
  gets it; a new agent under an older core never sees it. Both stay video only.
- The agent sets up one audio media beside the video. Order of preference: Opus,
  G.711, AAC. Anything else is reported as unsupported and the video goes on.
  A failed audio setup never fails the relay.
- Audio chunks use `track_id: "audio"`, `codec` (`opus`, `pcmu`, `pcma`, `aac`)
  and a `payload_format` that states rate and channels (`adts` for AAC).
- **PTS is in the video's 90 kHz clock.** gortsplib already puts all tracks on
  one timeline; the agent rescales. So `MediaChunk` needs no new field, and an
  older gateway passes audio through.
- **Audio has its own sequence numbers.** Sharing them would look like lost video
  to the recorders. `last_sequence` stays the video counter everywhere it is
  kept: the agent's upload acknowledgement and `RelayHeartbeat`, the gateway's
  `CameraMediaSessionTracker`, `CameraMediaIngressSession` and the chunk and
  heartbeat handlers of `CameraMediaSession` read it from video chunks only.
- Audio is dropped until the first video keyframe, and does not count towards
  the eight-chunk upload batch. It leaves with the next video chunk, or after
  100 ms.
- The media digest feed stays video only: `publishAccessUnitDigest` is called
  for video chunks only.

A switch takes effect by reopening the relay, since the relay is shared and may
never close by itself on a recorded camera. **This leaves a short gap in the
video recording**, usually one keyframe interval, and the page says so. When
listening is switched off, core also drops audio at once, before the reopen.
Live viewers of that camera see the same short interruption. This is the only
case in which sound may affect video, and it happens only when an administrator
changes a sound switch. A listener, a talker or a sound failure never causes it.
Alternative rejected for now: an agent command that changes tracks in place. It
avoids the gap but needs a new command and a second RTSP session.

### D4. Core splits audio from video at the door

`CameraMediaSession` and `CameraRelay.Pipeline` separate chunks by track before
anything else reads them. The recorder, GOP caches, `KeyframeCacheTee`, analysis
branches and websocket fan-out keep receiving video only and do not change.
Sequence tracking is video only as well (D3): an audio chunk never moves
`last_sequence` in the session, the ingress acknowledgement or the heartbeat.
Audio needs no keyframe cache: any packet can start playback.

### D5. Convert once per relay, in core, to Opus

| Camera sends | Work in core | Library |
| --- | --- | --- |
| Opus | none | - |
| G.711 | table lookup to PCM, Opus encode | `membrane_opus_plugin` |
| AAC | AAC decode, resample, Opus encode | `membrane_aac_fdk_plugin`, `membrane_ffmpeg_swresample_plugin` |

The converter starts with the first listener and stops with the last, and all
listeners share it. Expected cost is about 1 percent of a CPU core per listened
camera and nothing for the rest. **That is an estimate**; phase 3 measures it.

- *In the agent instead:* rejected. The agent is Go without a C codec, and small
  edge hosts would carry the cost for cameras nobody hears.
- *G.711 straight to the browser:* browsers accept it, but the Membrane sink only
  negotiates Opus. Patching the sink saves very little CPU.
- *FDK AAC licence:* the library's licence permits redistribution but grants no
  patent licence. It is already in the build closure. Because Opus and G.711 are
  preferred, AAC cameras are the only users. **The cheaper alternative is to ship
  phase 3 without AAC** and tell the operator to choose Opus or G.711 on the
  camera. Task 3.4 is therefore its own item.

### D6. Unmuting opens a viewer session with sound

A viewer session has no audio track unless it was created with `audio: true`.
Pressing the speaker creates a second session with both tracks, swaps the
picture when it plays, and closes the first. The cached GOP makes that quick.

- Permission is checked where the session is created, so no audio byte reaches a
  browser that may not listen. Muting closes the sound session the same way.
- The press is the user gesture browsers require. If playback with sound is
  still refused, the tile shows "Press to hear" and stays muted.
- Alternative rejected: renegotiating the open session. The signaling path
  handles one offer per session today.
- Alternative rejected: a separate audio-only connection. The browser would not
  keep it in step with the picture.
- **Sync.** Browsers align tracks only when they share a media stream id. The
  sink creates tracks without one, so the offer must be given a common id, and
  the player must keep both tracks in one stream; today a second track would
  replace the first. Target: sound within 100 ms of the picture.
- **Pacing.** `RTPPacer` (in `WebRTCViewerBin`, merged in PR #7660) sits after the H.264 payloader on the video pad only.
  The audio pad has its own payloader and must never pass through the pacer. The
  pacer delays the last packets of a frame by at most 50 ms, inside the target.
- **One unmuted tile.** Unmuting a tile mutes the other. Tiles start muted on
  every page load.
- **Websocket fallback has no sound** at first. The speaker says "Sound needs
  WebRTC". Adding it means a second decoder and hand-written sync, about one more
  PR; do it only if operators turn out to need it.

### D7. Talk session: the PTZ shape, with less machinery

`Camera.TalkSession` is one process per camera source, registered cluster-wide,
as `Camera.PtzSession` is: first come, owner monitored, no takeover, name shown
to others ("In use by <name>").

- **Press and hold.** The first press asks for the microphone, takes the session
  and opens the camera's talk channel. The button turns live only when the camera
  has accepted, so nobody speaks into nothing. The session is released 15 seconds
  after the last press, so a conversation does not reconnect each time.
- **Hold confirmations** use the PTZ hook: the browser confirms every 250 ms, and
  core forwards audio only while the last confirmation is under 1 second old. A
  release, blur, hidden page, closed tab or lost LiveView ends the talk.
- **Maximum 60 seconds per press**, with a visible countdown for the last 10. It
  is a constant until someone needs another value.
- Unlike a moving camera, a lost connection ends sound by itself. So there is no
  crash marker, retry or stop priority in the agent. It closes the camera side
  when the session closes, the control stream drops, or 20 seconds pass without
  audio.
- Permission is checked on open, on every press and on every hold confirmation.
  `Camera.TalkSession` re-checks `devices.cameras.audio.talk`, the live camera
  access behind it and `talk_enabled` with each 250 ms confirmation. If any is
  gone, the session stops forwarding audio and closes, so speech stops within
  about one second, as it does for a lost hold.

### D8. Transport for the operator's voice

```
browser mic --WebRTC (Opus)--> core-elx --ERTS--> gateway --control stream--> agent --> camera
```

- **Browser to core: WebRTC**, a receive-only session of its own, with the
  signaling, TURN credentials and expiry of the viewer sessions. The browser
  supplies Opus encoding, loss handling and echo cancellation.
  *Alternative: websocket.* It needs a recorder or encoder in JavaScript and adds
  delay on lossy networks. Choose it only if WebRTC proves unusable.
- **Core to agent: the existing control stream**, sent only to agents advertising
  `camera_talk`:

```
core -> agent  CameraTalkRequest   session_id, oneof
  open   { plugin_assignment_id, vendor_camera_id }
  audio  { seq, payload }                    one 20 ms packet
  close  {}
agent -> core  CameraTalkEvent     session_id, oneof
  opened { codec, sample_rate, channels }
  closed { reason }
  failed { failure_class }
```

  Speech is about 50 small packets and 4 to 8 KB a second for one camera. The
  interactive console already sends unpersisted frames this way. *Alternative: a
  new two-way media service.* It isolates speech from config pushes, but adds a
  service to agent, gateway and core. A large push can cause a short gap in
  speech; phase 5 measures it and that service is the fallback.
- Core converts to the codec named in `opened`, with the D5 libraries, so the
  agent never converts. The agent buffers at most 200 ms and drops the oldest.

### D9. The camera side

- **UniFi Protect.** The plugin that discovered the camera runs once, as it does
  to resolve a stream address, and posts `talkback-session` with the assignment's
  API key. It returns address, codec and rate to the agent, which sends RTP
  itself. The agent sends only to an address the assignment is allowed to reach.
  `409` becomes `in_use_elsewhere`.
- **ONVIF and RTSP.** The agent opens a second RTSP session with the back channel
  requested, using the address the plugin already resolves. The viewing relay is
  not touched.
- **AXIS.** Try the same back channel. If hardware refuses it, use
  `transmit.cgi`.

Addresses and credentials stay between plugin, agent and camera. No frame,
event, audit row, log or browser message holds them, and no new credential is
added.

### D10. Echo

- While the operator holds the button, the browser silences the camera's sound
  and restores it 300 ms after release. This is enough for push-to-talk and
  works with half-duplex cameras.
- The microphone is requested with echo cancellation, noise suppression and
  automatic gain.
- Other listeners hear the operator through the camera's microphone. If sound
  recording is on, that is recorded too, and the talk button's help says so.

### D11. Browser microphone and the security header

`SecurityHeaders` sends `microphone=()`, which blocks `getUserMedia` everywhere.
It becomes `microphone=(self)`. The browser still asks the user, and other
origins stay blocked. The owner approved this on 2026-12-22; the
`platform-security` delta records it.

It must apply to the whole application. The policy belongs to the page first
loaded, and LiveView navigation does not load a new one, so a header on `/cameras`
alone would fail for anyone arriving from another page. The scope is that any
first-party script, including trusted dashboard modules, could ask for the
microphone; the browser prompt is the remaining control. Camera, geolocation,
payment and screen capture stay denied. `getUserMedia` also needs HTTPS; without it, the button is
disabled with that reason.

### D12. Permissions

| Key | Label | Default |
| --- | --- | --- |
| `devices.cameras.audio.listen` | Listen to cameras | admin |
| `devices.cameras.audio.talk` | Talk through cameras | admin |

Both are scopable to device groups and require being allowed to view that camera
live. Neither implies the other. Recorded sound needs `listen` and
`devices.cameras.recordings.view`. An open listening session is checked again
every 60 seconds and closed if access is gone.

### D13. Audit

New append-only `platform.camera_audio_audits`, keeping the 90-day retention
window of `camera_ptz_audits` with a retention-compatible trigger: a
`BEFORE UPDATE OR DELETE` trigger refuses every update, and every delete of a
row younger than 90 days, measured by the database clock. A daily Oban prune
worker (scheduled on the `:maintenance` queue, like
`OtelServiceCatalogPruneWorker`) deletes rows older than 90 days. Tests use the
boxed sandbox, whose rollback the trigger does not see, and age rows by
inserting an old `inserted_at`; they never delete a young row. Rows: listening
started and ended, talk taken, each press (start, end, reason), talk released,
refused, and settings changed with old and new values.

- The row for listening or talk is written before any sound flows. If it cannot
  be written, the request is refused.
- Reading needs `settings.audit.view`, the permission that gates the other audit
  surfaces in `platform-security`. Permission to listen, talk or manage recording
  does not give it. Its default roles include operators, so an operator may see
  who listened without being able to listen.
- No row holds sound, a transcript, a level or an address.
- A second table rather than wider PTZ rows: the PTZ constraint requires speeds
  for each movement, and the two change for different reasons.

### D14. Recorded sound is stored beside the video (deferred)

Not approved for building. This is the design to start from if the owner decides
to record sound.

The packager, block format and playlist accept exactly one H.264 track. Two ways
to add sound:

| | Separate audio blocks (chosen) | Sound inside the video file |
| --- | --- | --- |
| Someone may view but not listen | server omits the audio playlist | server must rewrite every fragment |
| Existing recordings, digests, evidence | unchanged | new file format and hashes |
| Failure of audio | video continues | can end the recording |
| Delete sound, keep video | delete rows and objects | impossible |
| Cost | one more small object per block | none |

- AAC, because every browser plays it from HLS: copied when the camera sends AAC,
  otherwise encoded in core. Unlike live, this runs all day for each camera that
  records sound, so capacity must be measured before phase 8 is offered broadly.
- 32 to 64 kbit/s is roughly 350 to 700 MB per camera and day, a few percent of
  typical video.
- A companion table refers to the video block. Retention, holds and deletion
  follow that block.
- Audio has its own inbox. When it is full or fails, sound has a gap and video
  recording goes on.
- Playback adds an HLS audio rendition, only for users who may listen. The
  timeline player starts muted.
- Export offers "include sound", off by default, to users who may listen. Until
  the evidence provider covers audio, an evidence bundle says that it contains no
  sound.
- Clip search, thumbnails and detection read video blocks only and do not change.

### D15. Refusals

Wording shared with other camera surfaces: `camera_retired`, `camera_missing`,
`agent_offline`, `agent_upgrade_required`, `forbidden`, `in_use`. New:
`sound_disabled`, `no_microphone`, `no_speaker`, `no_audio_track`,
`unsupported_audio_codec`, `in_use_elsewhere`. The browser adds
`microphone_denied`, `microphone_missing` and `insecure_page`.

## Risks / Trade-offs

- Undocumented parts of the Protect talkback call could change or behave
  differently by model. Phase 5 starts with a hardware test before other work
  depends on it.
- Some networks let the agent reach the controller but not the camera. Talk then
  fails with a connection failure where the network reports one; plain UDP can
  also be dropped silently. The help page names the required access.
- Expected delay for talk is 300 to 600 ms. That is an estimate.
- Laws on sound differ by place. The product defaults to off and records who
  changed it; it does not decide what is lawful.

## Migration Plan

Additive: one nullable column, two tables, two permission keys, a wider check
constraint, two proto messages, later one companion table. Agents, plugins and
core may be upgraded in any order. Rollback: switch sound off, or remove the
buttons; video is unaffected.

## Owner Decisions (2026-12-22)

1. **Scope now:** build live listening and two-way talk.
2. **Who may listen and talk:** administrators only at first. Others can be added
   by role or device group. PTZ defaults to operators too, but hearing people is
   more sensitive than moving a camera.
3. **Recorded sound:** decided later, once live listening and talk are in use.
   Phases 8 to 10 are deferred. They are about a third of the work and carry the
   storage cost and the consent questions.
4. **Visitors:** the product gives no notice that someone listens. The settings
   page says that signs or consent may be needed.
5. **Microphone policy:** allowed for ServiceRadar's own origin, site-wide (D11).
6. **Hardware test:** short test sounds through the speaker of the owner's own
   front-door camera are allowed. Its name, address and identifiers stay out of
   the repository.

## Open Questions

None for phases 1 to 7b. Whether to record sound is open and blocks only phases 8
to 10.
