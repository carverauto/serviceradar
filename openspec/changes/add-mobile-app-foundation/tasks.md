## 1. Build proof (gates everything else)
- [x] 1.1 `mobile/` nested module; root Bazel ignores it; root CI unaffected.
- [x] 1.2 Minimal SwiftUI IPA built by Bazel on a macOS runner.
- [x] 1.3 Minimal Compose app bundle built by Bazel on Linux executors; `bundletool validate` passes. Record the outcome against the D6 fallback.
- [x] 1.4 Swift core library and one test on Linux executors.
- [x] 1.5 One property test and one fuzz target per platform, each shown to fail on a planted bug.

## 2. Shared
- [ ] 2.1 Design tokens and generators for Swift and Kotlin.
- [ ] 2.2 Stub server for `contracts/mobile/`.
- [ ] 2.3 `mobile/features.json`, its schema and the shared scenario format; entries for everything built so far.
- [ ] 2.4 Scenario runners in both cores, the feature enums and the feature list test. Prove it fails on an unlisted screen, a state that does not match the code and an exception without an approval link. First scenarios include a refused certificate, which the two cores report differently today.
- [ ] 2.5 Pull request check for changes to one app only, in BazelCI Mobile; the owner makes that check required. Release check with dates and approvals. The rule in `mobile/AGENTS.md` for people and agents.

## 3. Apps (both platforms)
- [ ] 3.1 Core: URL normalization, discovery, API client, errors, API level check.
- [ ] 3.2 Session: PKCE sign-in, single-flight refresh, secure storage, sign-out with revocation.
- [ ] 3.3 Installation list: add, switch, remove.
- [ ] 3.4 Shell: tabs, permission and feature gating, empty, error and offline states.
- [ ] 3.5 Biometric lock and app-switcher privacy screen.
- [ ] 3.6 Accessibility pass: screen reader labels, large text, contrast.
- [ ] 3.7 Screenshot and UI tests for setup, sign-in and the shell.
- [ ] 3.8 "About ServiceRadar" with the version, privacy policy, terms and support, and the links on the first screen.

## 4. CI
- [ ] 4.1 BuildBuddy action for Linux targets; GitHub workflow for macOS and the emulator; path filters and the docs-only contract updated.
- [ ] 4.2 swift-format and ktlint as Bazel targets and no-mistakes gates.
- [ ] 4.3 Scheduled fuzzing and nightly real-installation sign-in.
- [ ] 4.4 Dependency pinning, licence notices and Dependabot coverage.
- [ ] 4.5 Source layout check as a Bazel test in the PR gate: file length limit, and no test code in shipped targets. Prove it fails on an oversized file and on an embedded test.

## 5. Release
- [ ] 5.1 App records for `com.serviceradar.mobile` created in both stores.
- [ ] 5.2 Signing credentials in a protected environment.
- [ ] 5.3 `mobile-v*` workflow; first build on TestFlight and the Play internal track.
- [ ] 5.4 Install both store builds on physical devices and sign in to a self-hosted and a cloud installation.
- [ ] 5.5 Privacy declarations, export compliance and a review account for Apple and Google.
- [ ] 5.6 Release runbook in `docs/`.
