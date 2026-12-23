Each numbered phase is one PR of about 500 lines of code plus tests, through the
no-mistakes gate. Files stay near 500 lines. Load `test-audit` before writing
tests. Fixtures and sound samples are invented (tones, not speech). Hardware
checks use the owner's cameras with their approval.

## 1. Capability, switches, permissions
- [ ] 1.1 Migration and ingest: nullable `camera_sources.audio_capabilities`; a malformed report leaves the stored value.
- [ ] 1.2 Plugins report `audio`: UniFi Protect (`hasMic`, `hasSpeaker`), AXIS (`Properties.Audio`), ONVIF (audio sources and outputs).
- [ ] 1.3 `platform.camera_audio_settings` and `platform.camera_audio_audits` (trigger refuses every update and any delete younger than 90 days; daily prune worker removes older rows; read with `settings.audit.view`).
- [ ] 1.4 Permission keys in the catalog, scopable list and `device_group_grants` constraint; amend `add-device-group-grants` in the same PR.
- [ ] 1.5 Tests: descriptors with, without and with malformed audio; defaults are off; scoped and unscoped users; audit rows hidden from a user who may listen but lacks `settings.audit.view`. Audit tests run in the boxed sandbox and cover the trigger and the prune; unboxed tests delete the other rows they create.

Ship 1.1 and 1.2 as their own PR. The switches get no page until sound works.

## 2. Audio on the relay
- [ ] 2.1 Core first: split chunks by `track_id` in the media session and pipeline, and drop audio; `last_sequence` in `CameraMediaSession` (chunks and heartbeats), `CameraMediaIngressSession` and the gateway's `CameraMediaSessionTracker` counts video only. Test that an audio chunk leaves recording, sequence tracking, caches and websocket viewers untouched.
- [ ] 2.2 Agent: second RTSP media for Opus, G.711 or AAC; 90 kHz PTS; own sequence, with the upload acknowledgement and `RelayHeartbeat.last_sequence` tracking video only; `publishAccessUnitDigest` for video only; batch rule; `camera_audio` capability.
- [ ] 2.3 Core sends `audio: true` only to capable agents with listening on; reopen the relay when a switch changes.
- [ ] 2.4 Tests against a synthetic RTSP server: each codec, no audio track, unsupported codec, audio that stops while video goes on.

2.1 merges before 2.2 and 2.3.

## 3. Live sound in core
- [ ] 3.1 Audio branch: Opus passthrough and G.711 to Opus, started by the first listener, shared, stopped by the last.
- [ ] 3.2 Viewer sessions with `audio: true`: listen permission, audit row before sound, recheck every 60 seconds.
- [ ] 3.3 Common media stream id in the offer; audio pad bypasses `RTPPacer` (start from a `staging` that has PR #7660).
- [ ] 3.4 AAC to Opus, as its own PR. **Check the FDK AAC licence and patent terms first**; if they do not fit, ship without AAC (design D5).
- [ ] 3.5 Measure CPU per listened camera for each codec, and sync with a synthetic flash-and-tone source. Record the results in design D5 and D6.

## 4. Listening in the browser
- [ ] 4.1 Sound switch on the camera settings, with the consent note and the notice that changing it briefly interrupts live video and recording.
- [ ] 4.2 Speaker button and volume in the workspace and on `/cameras` tiles; one unmuted tile; both tracks in one stream; swap on play.
- [ ] 4.3 Messages for no track, websocket fallback, blocked playback and missing permission.
- [ ] 4.4 Verify in Chrome, Firefox and Safari on `demo` with one Opus and one G.711 or AAC camera.

## 5. Talk: agent and UniFi Protect
- [ ] 5.1 **Hardware test first**, on the owner's own front-door camera, with short test sounds only (approved 2026-12-22; no identifiers in the repository): codec and rate returned, payload type, packet length, channels, whether the address is the camera's, how a session ends, how long `409` lasts, API key rights. Update the vendor table.
- [ ] 5.2 Proto `CameraTalkRequest` and `CameraTalkEvent`; gateway forwarding bound to the authenticated agent; `camera_talk` capability.
- [ ] 5.3 Plugin: create a talkback session for one camera of its assignment.
- [ ] 5.4 Agent: one talk session per camera, newest wins; RTP sender; 200 ms buffer; close rules; destination check.
- [ ] 5.5 Tests with a synthetic controller and RTP receiver: `409`, no key, destination not allowed, stream loss, silence timeout.
- [ ] 5.6 Measure speech gaps while a large config push runs on the same stream.

## 6. Talk: core session
- [ ] 6.1 `Camera.TalkSession`: one talker, 15 second release, holds that re-check the talk permission, camera access and `talk_enabled` every 250 ms, 60 second limit, owner monitor, refusals, audit before sound.
- [ ] 6.2 WebRTC receive session for the microphone; conversion to the camera's codec.
- [ ] 6.3 Close when the switch or permission is withdrawn (found by the hold re-check while talking), or the camera is retired or missing.
- [ ] 6.4 Tests: two talkers, closed browser, lost holds, limit reached, permission revoked and `talk_enabled` switched off while talking (speech stops within 1 second).

## 7. Talk: browser
- [ ] 7.1 `microphone=(self)` in the web-ng `SecurityHeaders` default and its test; camera, geolocation, payment and the other denied features stay denied. In the same PR, amend the desktop-session header scenario in `harden-remote-access-security`.
- [ ] 7.2 Push-to-talk button with states (connecting, live, in use by name, refused), countdown, keyboard hold, mute of the camera while talking.
- [ ] 7.3 Hook and LiveView tests; verify from a page reached by LiveView navigation.
- [ ] 7.4 Verify on the camera of 5.1: talk, release, close the tab while talking, second operator. Read the audit rows.
- [ ] 7.5 `docs/docs/`: switches, permissions, consent, network access the agent needs, vendor differences.

## 7b. Talk on other cameras
- [ ] 7b.1 RTSP back channel sender in the agent for ONVIF and RTSP cameras.
- [ ] 7b.2 AXIS: test the back channel on hardware; add `transmit.cgi` only if it does not work.

## Deferred: phases 8 to 10
Recorded sound is not approved for building. The owner decides after live
listening and talk are in use (decision of 2026-12-22). If this change is archived
first, move these phases, design D14 and the requirement "Recorded sound is
separate from recorded video" to their own change.

## 8. Recorded sound: storage (deferred)
- [ ] 8.1 Audio inbox and AAC packager, separate from video.
- [ ] 8.2 Companion table and objects; retention, holds and deletion follow the video block; space figures include sound.
- [ ] 8.3 `record_enabled` switch. Measure CPU and storage per camera.
- [ ] 8.4 Tests: audio failure leaves video recording; deletion of a video block deletes its sound.

## 9. Recorded sound: playback (deferred)
- [ ] 9.1 Check that the player build in use (`hls.js/light`) supports separate audio renditions; switch to the full build if not, and note the added page weight.
- [ ] 9.2 HLS audio rendition for users who may listen; audit of playback windows with sound.
- [ ] 9.3 Timeline player: mute by default, sync check across blocks and gaps.

## 10. Recorded sound: export (deferred)
- [ ] 10.1 "Include sound" option, off by default, with permission and audit.
- [ ] 10.2 Evidence bundles state that they contain no sound until the provider supports it.
