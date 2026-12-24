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

### D3. The phone limits its own live sessions

The server has no limit on live cameras for each user (branch
`fix/remove-live-camera-limit`). The limit on a phone is decoding and battery,
so the app sets it. The app holds live sessions only for visible tiles, and at
most four at once. Other tiles show posters. A session closes when its tile
leaves the screen, and when the app goes to the background without picture in
picture.

After a lost connection the app tries again with growing pauses, up to 30
seconds, with a random spread. Then many phones do not return at the same
moment after a server restart.

### D4. Playback tickets

`POST` to a recording or timeline range returns a playlist URL carrying a ticket
bound to the user, grant, camera and range, valid for up to 15 minutes and
renewable. It authorizes media reads only. The playlist's own URLs carry the
ticket. Tickets are redacted from logs. Revoking the grant invalidates them, and
so does the local-login rule when it refuses the password sign-in behind one: the
app's own token may run out before the ticket does.

A ticket does not replace the permission check. Every request made with a
ticket (playlist, init segment, media segment) also checks the user's current
camera and recording permission through `CameraArchiveAccess`, as the bearer
routes do today. Timeline thumbnails are not read with a ticket: the app reads
them with its bearer token through
`GET /api/cameras/:camera_source_id/timeline/thumbnails/block/:id`, which checks
the same current permission on every request. Taking away a permission or a device-group grant
stops playback at the next request; it does not wait for the ticket to expire.
Attaching headers through undocumented AVFoundation options was rejected.

### D5. Cellular data

On a metered connection the app requests the lowest suitable profile and pauses
wall tours by default.

## Risks / Trade-offs

- Walls are not built yet. The app feature lands after the server phases and is
  tested against their contract fixtures.
- Prebuilt WebRTC adds noticeable app size and a supply-chain dependency.
