## Decisions

### D1. WebRTC is the only live transport

The websocket stream is authenticated by a same-origin browser cookie, so it is
not available to the apps. When an installation has WebRTC disabled, the app
shows posters and recordings and says live view is off. A second live transport
for that case is not planned.

ICE servers and TURN credentials come from the signalling response, as on the
web.

### D2. Prebuilt WebRTC libraries, pinned

Building libwebrtc is impractical. Each app uses a maintained prebuilt binary,
pinned by version and digest and listed in the licence notices. Task 1.1 picks
them, and must confirm H.264 decoding on both platforms and record what happens
with H.265, which the relay can also carry.

### D3. The server's live budget decides

The app asks for the budget and holds live sessions only for visible tiles.
Phones use a lower ceiling, the smaller of the server's budget and four, because
decoding and battery are the limit. Other tiles show posters. Sessions close
when the app goes to the background unless picture in picture is active.

### D4. Playback tickets

`POST` to a recording or timeline range returns a playlist URL carrying a ticket
bound to the user, grant, camera and range, valid for up to 15 minutes and
renewable. It authorizes media reads only. The playlist's own URLs carry the
ticket. Tickets are redacted from logs. Revoking the grant invalidates them.
Attaching headers through undocumented AVFoundation options was rejected.

### D5. Cellular data

On a metered connection the app requests the lowest suitable profile and pauses
wall tours by default.

## Risks / Trade-offs

- Walls are not built yet. The app feature lands after the server phases and is
  tested against their contract fixtures.
- Prebuilt WebRTC adds noticeable app size and a supply-chain dependency.
