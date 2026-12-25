# Change: Native iOS and Android apps: foundation, build and release

**Status, 2026-12-24: stopped.** Work on the two native apps has ended. Their code stays
under `mobile/`, but no CI check builds or tests it any more, so the CI requirements of this
change do not apply to it. The app that replaces them brings its own checks. The server tests
still check the answers and queries in `contracts/mobile/`, but nothing plays its `scenarios/`.

## Why

ServiceRadar has no mobile client. Operators need dashboards, devices, alerts,
logs and cameras on a phone, from any installation they use. The only native
code today is FieldSurvey, an iOS survey tool with its own password log-in, no
Bazel app build and no CI.

This change is the second of seven. It delivers two installable apps that connect
to an installation, sign in and show a home screen, together with the build,
test and release path the later changes rely on:

1. `add-mobile-oauth-and-api`: server sign-in and API
2. `add-mobile-app-foundation`: this change
3. `add-mobile-dashboards-and-observability`
4. `add-dashboard-sdk-mobile-views`
5. `add-mobile-cameras`
6. `add-mobile-push-notifications`
7. `integrate-fieldsurvey-into-mobile-app`

## What Changes

- A Swift/SwiftUI app for iOS and iPadOS and a Kotlin/Jetpack Compose app for
  Android, in this repository under `mobile/`.
- Setup by installation URL, browser sign-in, several saved installations,
  secure token storage and optional biometric lock.
- One design language with shared tokens, a five-tab shell, light and dark.
- Bazel builds and tests for both apps; CI on pull requests; signed release
  builds to TestFlight and the Google Play internal track.
- Unit, property, fuzz, screenshot and UI tests on both platforms.

## Impact

- Affected specs: new `mobile-app`, new `mobile-app-delivery`.
- Affected code: new `mobile/`, a new GitHub Actions workflow, `buildbuddy.yaml`,
  `.no-mistakes.yaml` gates for Swift and Kotlin formatting.
- Depends on: `add-mobile-oauth-and-api` section 1 for real sign-in. The app
  shell and the build work can start before it.
- Needs from the owner: app records in the existing Apple Developer and Google
  Play accounts, and signing credentials as protected CI secrets.
