# ServiceRadar Flutter Mobile Client

Cross-platform Flutter mobile client (`com.serviceradar.mobile`) for iOS and
Android, living alongside `mobile/ios/` and `mobile/android/` while the Flutter
implementation is verified on physical devices.

On Android, Connect lets autofill offer to save the server address only after
sign-in succeeds. From the top level of a secondary tab, Back returns to Home.
While the app loads its lock settings or waits for you to unlock it, neither
the Back button nor the predictive Back gesture dismisses the screen underneath.

Live camera views start muted. If the stream includes audio, tap the speaker
to unmute or mute it. The view keeps your choice when it reconnects. The
speaker stays disabled for video-only streams, and recordings play muted.
If the app returns behind App Lock, for example after leaving
Picture-in-Picture, live audio is muted again; unmute it after unlocking.

## Camera playback

On supported devices, Picture-in-Picture (PiP) keeps live video or a recording
visible while you use another app.

- On iOS, tap **Picture in Picture** in the camera view or in full screen.
- On Android, go to the Home screen while live video or a recording is
  playing. PiP opens automatically if the device allows it.

Time away counts toward your App Lock timeout. If the timeout expires,
the video can keep playing in PiP, but you must unlock when you return.

## Privacy and licenses

Open **Privacy policy** on the connection screen before signing in or in
**Settings**. If the browser cannot open it, copy the address from the dialog.
See [Attributions](./store/metadata/en-US/attributions.md) for asset credits
and how to inspect package licenses in the app.

## Toolchain and CI

`mobile/flutter/` intentionally uses the standard Flutter/Dart CLI toolchain
outside the nested `mobile/` Bazel module (no `BUILD.bazel` files live here) so
server PRs and `BazelCI Mobile` remain unaffected. The
[Mobile Flutter workflow](../../.github/workflows/mobile-flutter.yml) defines
the pull request filters and packaging checks, including Android release
signing and an unsigned iOS build.

For development through the debug APK build, run these commands from the
repository root on a Flutter development machine:

```bash
cd mobile/flutter
flutter pub get --enforce-lockfile
dart run tool/generate_tokens.dart
git diff --exit-code lib/theme/tokens.g.dart
dart format --output=none --set-exit-if-changed lib test tool
flutter analyze
flutter test
flutter build apk --debug
```

## Shared Contracts and Design Docs

- Design system tokens are generated from `tool/tokens.json` into
  `lib/theme/tokens.g.dart` via `dart run tool/generate_tokens.dart`.
- Shared staging scenarios under `contracts/mobile/scenarios/` are executed by
  `test/core/scenario_runner_test.dart`.
- Architecture, build-system exception, and API contracts:
  [Add mobile app foundation design](../../openspec/changes/add-mobile-app-foundation/design.md#addendum-2026-12-24-flutter-client-alongside-native-apps).
- iOS LiDAR FieldSurvey `MethodChannel` bridge (`com.serviceradar.mobile/fieldsurvey`):
  [Integrate FieldSurvey into mobile app design](../../openspec/changes/integrate-fieldsurvey-into-mobile-app/design.md#addendum-2026-12-24-flutter-methodchannel-bridge-on-ios).
- Store release packaging (TestFlight / Google Play) and signing templates:
  [Mobile store release guide](./store/README.md).
