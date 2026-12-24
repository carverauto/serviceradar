## 1. Media proof
- [ ] 1.1 Choose and pin WebRTC libraries; play an H.264 relay on a physical device on each platform; record H.265 behaviour.

## 2. Server
- [x] 2.1 Playback tickets for recordings and timeline; log redaction; `CameraArchiveAccess` checked on every ticket request (playlist, init, segment) and on every bearer-token timeline thumbnail request; tests for expiry, wrong camera, wrong range, revoked grant, and a permission or device-group grant removed while the ticket is still valid.
- [x] 2.2 Camera routes in the `mobile` allowlist; contract fixtures for cameras, posters and signalling.

## 3. Apps (both platforms)
- [ ] 3.1 Camera browser with posters and capture times.
- [ ] 3.2 Live view: open, reconnect with growing pauses up to 30 seconds and a random spread, close, errors, picture in picture.
- [ ] 3.3 `camera_grid` panel: paging, pins, tours, promotion, at most four live tiles.
- [ ] 3.4 Recording and timeline playback.

## 4. Tests
- [ ] 4.1 State-machine property tests: over arbitrary scroll, background and network events, open sessions never exceed four, only visible tiles hold a session, and every opened session is closed. Reconnect pauses grow, never exceed 30 seconds, and are spread at random.
- [ ] 4.2 Fuzz signalling payload and timeline decoding.
- [ ] 4.3 On-device check against a real relay, including a cellular network through TURN.
