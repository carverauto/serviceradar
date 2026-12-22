## 1. Media proof
- [ ] 1.1 Choose and pin WebRTC libraries; play an H.264 relay on a physical device on each platform; record H.265 behaviour.

## 2. Server
- [ ] 2.1 Playback tickets for recordings and timeline; log redaction; tests for expiry, wrong camera, wrong range and revoked grant.
- [ ] 2.2 Camera routes in the `mobile` allowlist; contract fixtures for cameras, posters, budget and signalling.

## 3. Apps (both platforms)
- [ ] 3.1 Camera browser with posters and capture times.
- [ ] 3.2 Live view: open, reconnect, close, errors, picture in picture.
- [ ] 3.3 `camera_grid` panel: paging, pins, tours, promotion, budget.
- [ ] 3.4 Recording and timeline playback.

## 4. Tests
- [ ] 4.1 State-machine property tests: over arbitrary scroll, background and network events, open sessions never exceed the budget and every opened session is closed.
- [ ] 4.2 Fuzz signalling payload and timeline decoding.
- [ ] 4.3 On-device check against a real relay, including a cellular network through TURN.
