# Change: Bring FieldSurvey into the iOS app and prepare it for Android

## Why

FieldSurvey is a separate iOS app with its own log-in, settings and look. It
stores the user's ServiceRadar password and uses the OAuth password grant, so it
does not work with SSO. Its Xcode project has no Bazel app build and no CI.
Surveyors should use the one ServiceRadar app.

Android comes later. What makes a later port cheap is a written, tested contract
for the data and the Sidekick API, instead of formats defined only by Swift code.

## What Changes

- FieldSurvey becomes a feature module of the iOS app, shown on devices with
  LiDAR, using the app's session and design system.
- **BREAKING:** the standalone FieldSurvey app and its Xcode project are removed
  once the module matches it. Saved surveys can be exported and imported.
- The survey session bundle, Arrow streams, coordinate frame and Sidekick API
  become a platform-neutral contract with shared test vectors.
- Survey logic with no Apple dependency moves to a library that builds and tests
  on Linux.
- Removed: the stored backend password, the hard-coded radio serial number and
  LAN address, and the native Wi-Fi and Bluetooth scanning that
  `refactor-fieldsurvey-ios-capture-review` already ruled out as survey sources.

## Impact

- Affected specs: new `mobile-field-survey`, new `field-survey-contract`.
- Affected code: `swift/FieldSurvey/**` moves under `mobile/`, the Arrow Swift
  package and its regression tests, workflow path filters, the
  `rust/fieldsurvey-sidekick` contract tests, the `mobile` scope allowlist.
- Related: `refactor-fieldsurvey-ios-capture-review` and
  `add-fieldsurvey-sidekick-bridge` keep their open physical-device tasks. They
  are done against the integrated app.
- Not in this change: Android survey capture.
