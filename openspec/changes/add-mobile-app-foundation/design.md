## Context

The server is a Phoenix application with bearer-token APIs and SRQL. The
repository builds with Bazel 9.2 and tests on BuildBuddy Linux executors. Apple
builds need macOS and Xcode; existing macOS jobs use GitHub-hosted runners.
Local builds on the shared workstation are not allowed.

## Goals / Non-Goals

- Goals: native look and performance, one behaviour on both platforms, all tests
  that can run on Linux run on the existing executors, repeatable releases.
- Non-Goals: administration and settings screens, dashboard authoring, a shared
  cross-platform runtime, tablets as a separate product, app store listing copy.

## Decisions

### D1. Two native apps, no shared runtime

SwiftUI and Compose, each idiomatic. What they share is data: API contract
fixtures, design tokens and written behaviour specs. Kotlin Multiplatform was
rejected because FieldSurvey (ARKit, RoomPlan), video and push are platform
code, so little would be shared and the Swift build would gain a Kotlin
toolchain.

A responsive web view was the cheaper alternative. It would reuse the existing
UI, but gives poor push, video and offline behaviour, cannot host FieldSurvey,
and risks App Store rejection as a wrapped site.

### D2. Layers

Each app has a platform-free core (API client, session state, SRQL row decoding,
models) with no UI or OS imports, then feature modules, then the app target. The
Swift core uses Foundation and swift-crypto only, so it compiles and tests on
Linux. FieldSurvey plugs in as a feature module.

### D3. Minimum versions

iOS 18 and Android 10 (API 29). FieldSurvey's project currently asks for iOS
26.2; its code is marked available from iOS 16, so it can come down.

### D4. Installations

A user adds an installation by URL. The app normalizes it, requires HTTPS, reads
the discovery document and only then opens sign-in. Cloud and self-hosted follow
the same path. Several installations can be saved. Each has its own tokens,
cache and push registration, and one is active at a time.

Private certificate authorities are common on-premises. Both apps trust the
system store plus CAs the user or their MDM installed. There is no switch to
ignore certificate errors.

### D5. Interface

Five tabs: Home, Dashboards, Devices, Observe, Cameras. Alerts open from Home
and from notifications; search is available from every tab; FieldSurvey appears
under a More menu on supported hardware. A tab is hidden when the user lacks the
permission or the installation lacks the feature. Colours, type, spacing and
status meanings come from one token file that generates Swift and Kotlin sources.
Status never relies on colour alone, and text scales with the system setting.

### D6. Bazel layout

The apps form a nested Bazel module, `mobile/`, with its own `MODULE.bazel` and
lock file. The root graph pins `rules_java` 9.1 and a patched `rules_kotlin` 1.9,
while current `rules_android` asks for `rules_java` 10 and Compose needs
`rules_kotlin` 2.x. Sharing one graph would upgrade the toolchain of every
server target to ship an app, and would add Android SDK fetches to server CI.
The nested module reads `contracts/mobile/` through a relative repository rule.

Versions with Bazel 9 in their published test matrix: `rules_apple` 5.5,
`rules_android` 0.8, `rules_kotlin` 2.5. `rules_swift` 4.5 requires Bazel 8 or
later. `rules_xcodeproj` 4.1 lists only Bazel 8 and is a convenience for
opening Xcode, so nothing depends on it.

The first task is a time-boxed proof: a Compose app bundle and a SwiftUI IPA
built by Bazel in CI. The `rules_android` README still warns that its rules may be incomplete, so the
fallback is stated now: if it cannot produce a signed, Play-accepted app bundle,
Gradle packages the bundle from the same sources, and Bazel keeps the libraries
and tests. Other fallbacks need a new decision.

Outcome (2026-12-22): Bazel builds both. The Compose bundle builds on the Linux
executors and passes `bundletool validate`; the SwiftUI app builds for the simulator
on a macOS runner. Not yet proven: a signed bundle accepted by Play and a signed
device IPA, which need the release credentials (section 5). The Gradle fallback
stays until Play accepts one. Compose library versions are pinned by hand in
`mobile/MODULE.bazel`, because neither Maven resolver handles Compose's Android
variants unaided.

### D7. Tests

| Kind | iOS | Android | Runs on |
| --- | --- | --- | --- |
| Unit | Swift Testing | JUnit | Linux executors (core), macOS (UI modules) |
| Property | PropertyBased (`swift-property-based`) | Kotest property | Linux executors |
| Fuzz | libFuzzer, swift.org toolchain | Jazzer | Linux executors |
| Screenshot | swift-snapshot-testing | Roborazzi on Robolectric | macOS; Linux executors |
| UI | XCUITest on a simulator | Compose UI tests on an emulator | GitHub runners |

Xcode's own toolchain has no libFuzzer, which is one more reason the Swift core
builds on Linux. Property tests cover the parts with many states: URL
normalization, token refresh, SRQL row decoding, time ranges and paging. Fuzz
targets cover everything that parses bytes from a network. Pull requests replay
the saved corpus with a short time budget; a scheduled job runs longer and saves
new inputs.

UI tests run against a stub server that serves `contracts/mobile/`. One nightly
flow signs in to a disposable real installation.

Tests live beside the code in their own `Tests/` (Swift) or `tests/`
(Kotlin) directories and their own Bazel targets. No test, preview fixture or
test double sits in a file that ships. Source and test files are kept near 500
lines; when a file approaches that, split it by responsibility. A Bazel test
enforces a hard limit of 600 lines and the separation, so the rule does not
depend on reviewers.

### D8. CI and release

Linux-capable targets run on BuildBuddy. Apple targets run on GitHub-hosted
macOS runners with the BuildBuddy cache. Both are filtered to `mobile/` and
`contracts/mobile/` so server pull requests do not pay for them.

Mobile versions are independent of the server's. A `mobile-v*` tag builds,
tests, signs and uploads to TestFlight and the Play internal track. Promotion to
external testers or production is a manual step in each store. Signing material
lives in a protected GitHub environment. Google Play access uses workload
identity federation, so no long-lived key is stored. App Store Connect needs an
API key.

### D9. Compatibility

Apps in the store meet servers of many ages. Discovery reports an integer API
level. The app supports a range, and tells the user which side is too old.

### D10. Data on the phone

Tokens go in Keychain or Keystore-backed storage, never in backups. Cached
responses are encrypted, limited in size and deleted at sign-out. The apps
contain no third-party analytics. Crash reports use the stores' own reporting.

### D11. One feature list for both apps

`mobile/features.json` is the contract between the two apps. Every user-visible feature has one
entry with an ID, the spec requirement it implements, its scenario files, its UI tests, and a state
per platform:

- `done`: the shared scenarios pass for what the core decides, and a UI or screenshot test shows the
  feature in the app. A feature without core behaviour needs only the UI test;
- `planned`: not finished, with an issue number;
- `exception`: differs on purpose. It needs a reason (`missing_hardware`, `missing_os_feature`,
  `store_policy`, `owner_decision`), what the user sees instead, a link to the product owner's
  approval in this repository, and a review date.

Shared scenarios are data files under `contracts/mobile/scenarios/`: given this server answer or
transport failure (offline, refused certificate, cancelled) and these actions, the core reports
this. Each core's runner reads `features.json`, runs every scenario of the features marked `done`
on its platform, and fails on a missing file or an action it does not know.

What enforces it:

1. **Code declares its features.** Each app lists its screens and actions in one enum whose cases
   are feature IDs, and navigation uses that enum, so a new screen cannot be reached without a
   case. A Bazel test compares both enums with the list. An ID missing from the list fails and is
   named. So does an ID in an app whose state there is not `done`, unless the case is marked
   unreleased, which keeps it out of store builds. The test also checks that every entry is complete.
2. **Pull requests.** A pull request that changes the shipped code of one app only must also change
   `features.json`, or carry `Mobile-Parity: ios-only <reason>` (or `android-only`) in the commit
   that does so. The line covers only its own commit. Shipped code is `mobile/ios/**` and
   `mobile/android/**` without `Tests/`, `tests/` and `fuzz/`. If the merge base cannot be found, the
   check fails. It runs in the BazelCI Mobile action, which becomes a required check.
3. **Releases.** A release tag fails while a feature is `done` on one platform and `planned` on the
   other, while an exception's review date has passed, or when an approval was not written by the
   product owner. Dates are not checked in Bazel tests, where they would break unrelated work.

A release needed while a feature is half finished, such as a security fix, keeps the feature marked
unreleased, or uses an `owner_decision` exception with a near review date.

What must match is what a user can do and what they are told. Layout, navigation gestures and
system controls follow each platform. FieldSurvey (capture, review, import and upload) starts as an
`owner_decision` exception: its Android version is a later project.

## Cost

- Recurring: Apple Developer and Google Play fees, macOS CI minutes if the
  repository ever becomes private, and two codebases for every mobile feature.
- Smallest useful release: this change plus the server change and read-only
  dashboards, devices and alerts. Cameras, push and FieldSurvey can each follow
  or be dropped independently.

## Risks / Trade-offs

- Android Bazel rules are immature: see the stated fallback in D6.
- A nested module means a second lock file to update.
- Google Play requires a 12-tester, 14-day closed test only for personal accounts
  created after 13 November 2023. The owner's store accounts are older, so it
  does not apply.

## Owner decisions (2026-12-21)

- The application ID is `com.serviceradar.mobile` on both stores. It cannot
  change after the first upload.
- The existing Apple and Google Play accounts are used.

## Addendum (2026-12-24): Flutter client alongside native apps

An approved Flutter client lives under `mobile/flutter/` beside the existing
`mobile/ios/` and `mobile/android/` apps until the Flutter client is verified
on real devices and accepted as a replacement. Neither native tree is removed
during this transition.

### Toolchain and CI exception to Bazel

The Flutter client uses the standard Flutter/Dart toolchain (`pubspec.yaml`,
`dart format`, `flutter analyze`, `flutter test`, `flutter build apk`) rather
than the nested Bazel module in `mobile/`. It is verified in its own GitHub
Actions workflow (`.github/workflows/mobile-flutter.yml`) scoped strictly to
`mobile/flutter/**`, the shared fixtures under `contracts/mobile/**` that its
tests read, and `.github/workflows/mobile-flutter.yml` with the shared
docs-only negation tail from `build/ci/detect_docs_only.py`. Server pull
requests and BazelCI Mobile remain unaffected.

### Shared contracts

The Flutter client consumes the same OpenAPI specifications, synthetic test
fixtures under `contracts/mobile/`, and Shift design tokens (generated via
`dart run tool/generate_tokens.dart` into `lib/theme/tokens.g.dart` and checked
for drift in CI). Dashboard favorite mutations follow the server contract:
`POST /api/mobile/v1/dashboards/favorite` with `{"type", "id", "favorite"}`.
