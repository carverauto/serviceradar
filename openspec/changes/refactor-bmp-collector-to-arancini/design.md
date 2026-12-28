## Context

ServiceRadar's collector and the standalone Arancini project use the same
route model. An external dependency keeps parser and state-store fixes in
one place. Both Cargo and Bazel resolve its revision from the workspace lock.

## Decisions

- Receive BMP v3 frames over TCP. Bound frame size, elapsed read time,
  connection count and the combined number of prefixes per update.
  Derive Add-Path from both OPEN messages on Peer Up for each peer,
  direction and address family. Clear negotiation on Peer Down or
  disconnect. Decode unnegotiated families without path IDs. Reject
  malformed or repeated MP carriers before dispatch. A simultaneous
  announcement supersedes a withdrawal only for the same route and path.
- Use one `ARANCINI_CAUSAL` stream. The subject selects the decoder. Route
  announcements and withdrawals both use `arancini.updates.>`. A standard,
  unpacked Cap'n Proto `Update` carries direction, optional Add-Path ID,
  attributes and timestamps. The writer reads segments from the message.
  Presence bits distinguish absent attributes and path IDs from zero.
  See the [collector README](../../../rust/bmp-collector/README.md) for
  timestamp handling.
- Use `BmpPeerEvent` on `arancini.peers.>` and `BmpRouterEvent` on
  `arancini.routers.>`. The writer forwards typed state and the source
  sequence to Core. The dedicated state owners project peer and router
  transitions. The writer handles the routing and event rows.
- Reject invalid frames before storing rows. There is no format probing
  or second JSON consumer. Require a non-empty subject suffix under
  `arancini.updates.>`, `arancini.peers.>` or `arancini.routers.>`, and
  dead-letter bare subjects or invalid wire payloads.
- Keep the collector's bounded publish queue and explicit acknowledgement
  deadline. A full stream rejects a new message, and a rejected publish
  fails the router session. The stream retains admitted data for replay.

## Validation

Construct BMP and BGP frames from synthetic fields. Exercise live TCP to
JetStream and the writer, including a synthetic withdrawal and peer state
handoff. Test missing and zero attributes, both address families, an
oversized path, malformed inputs and replay. Measure the warmed writer's
allocations and compare encoding and transform costs with Criterion.

## Rollout

Pause intake and finish pending work before switching the writer and Core.
Resume with the binary collector. Replaying a retained record with the wrong
wire format produces a dead letter. The collector README describes stream
sizing, subject forms, and restart behavior.
