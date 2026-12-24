## Context

About 12,000 lines of Swift. The largest views exceed 1,600 lines. Capture uses
ARKit and RoomPlan. RF data comes from a Raspberry Pi Sidekick over local HTTP,
as Arrow streams. Uploads go to `/v1/field-survey/*`.

## Decisions

### D1. Contract first, then move

The contract is written and tested against the current app before the code moves,
so the move can be checked against it.

| Part | Contents |
| --- | --- |
| Session bundle | Manifest with version, site metadata, streams, artifacts |
| Streams | Arrow schemas for RF, pose and spectrum observations |
| Frame | Right-handed, metres, Y up, gravity-aligned; monotonic and UTC time |
| Room geometry | Neutral floor plan (walls, openings); USDZ and point clouds optional |
| Sidekick API | Pairing, configuration, capture control, observation streams |
| Capabilities | What a capture device provides: pose, room geometry, depth |

ARKit and ARCore both use a right-handed, Y-up, metric frame, so the frame suits
both. Android has no RoomPlan equivalent. The contract therefore makes room
geometry optional, and a pose-and-RF-only survey is valid from the start on the
server and in review.

### D2. Module split

- Survey core: models, coverage interpolation, access point localization, Arrow
  encode and decode, bundle format. No Apple frameworks; tested on Linux. It
  replaces `simd` types with a small vector type.
- iOS capture: ARKit, RoomPlan, SceneKit, Metal.
- Sidekick client: uses the contract.

Views over 1,000 lines are split as they move. Behaviour changes beyond the
listed removals are separate pull requests.

### D3. One session

Uploads use the app's session under the `mobile` scope with the `/v1/field-survey`
routes added. A survey started offline is stored on the phone and uploaded later.
It must not be lost when a session expires or the app is terminated, and it stays
until the server confirms every part. A session is bound to the installation it
was started for.

Sidekick tokens stay separate: the Sidekick is a local device, not an
installation.

### D4. Permissions

Camera, local network and location prompts appear only when a survey starts, so
users who never survey are not asked. Cleartext HTTP is allowed to local network
addresses for the Sidekick only.

### D5. Values to replace

The settings code ships a radio serial number and a private address as defaults.
They are removed, not replaced: the Sidekick reports its radios, and the address
comes from discovery or entry.

## Risks / Trade-offs

- ARKit and RoomPlan cannot be tested in CI. Recorded synthetic pose streams
  cover everything after capture; capture itself needs a physical-device check
  before the old app is removed.
- FieldSurvey raises the main app's size and review scope. Apple reviewers will
  see hotspot and Wi-Fi entitlements and need an explanation.

## Addendum (2026-12-24): Flutter MethodChannel bridge on iOS

The Flutter client in `mobile/flutter/` integrates FieldSurvey over a dedicated
`MethodChannel` named `com.serviceradar.mobile/fieldsurvey`. On iOS,
`FieldSurveyPlugin.swift` is compiled into the `Runner` target and registered
in `AppDelegate.didInitializeImplicitFlutterEngine(_:)`.

- `checkCapability` reports LiDAR scene-reconstruction availability on device
  and returns unavailable on simulators or non-LiDAR hardware.
- `startSurvey` and `uploadSurvey` accept the active `serverUrl` and
  `bearerToken` from the Flutter app session without storing credentials or
  hardcoded hosts inside the plugin.
- Camera permission is requested lazily only when a user starts a survey.
- On Android (and non-LiDAR hardware), `FieldSurveyChannel` returns a graceful
  unavailable state without invoking platform capture APIs.
