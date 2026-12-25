# ServiceRadar Flutter Mobile Client

Cross-platform Flutter mobile client (`com.serviceradar.mobile`) for iOS and
Android, living alongside `mobile/ios/` and `mobile/android/` while the Flutter
implementation is verified on physical devices.

## Toolchain and CI

`mobile/flutter/` intentionally uses the standard Flutter/Dart CLI toolchain
outside the nested `mobile/` Bazel module (no `BUILD.bazel` files live here) so
server PRs and `BazelCI Mobile` remain unaffected. Pull requests touching this
tree or the shared fixtures under `contracts/mobile/` are verified by
`.github/workflows/mobile-flutter.yml`:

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
