## ADDED Requirements

### Requirement: Bazel builds and tests both apps
The repository SHALL build the libraries and run the tests of both apps through Bazel, in a module separate from the server's module graph.
Adding the apps MUST NOT change the toolchain versions used by server targets. The Android app bundle MAY be packaged by Gradle only if the recorded build proof shows Bazel cannot produce a bundle Google Play accepts.

#### Scenario: Server build unaffected
- **WHEN** the mobile module is added
- **THEN** the root module lock file is unchanged

### Requirement: Mobile changes are tested on pull requests
CI SHALL run unit, property, corpus-replay fuzz, screenshot and UI tests for both apps on every pull request that changes the apps or the mobile contract, and SHALL skip them otherwise.

#### Scenario: Contract change
- **WHEN** a pull request changes `contracts/mobile/`
- **THEN** both apps' tests run

#### Scenario: Server-only change
- **WHEN** a pull request changes neither the apps nor the contract
- **THEN** no macOS or emulator job starts

### Requirement: Parsers of untrusted input are fuzzed
Every app component that parses bytes received from a network SHALL have a coverage-guided fuzz target, a committed synthetic corpus and a scheduled longer run.
An input that caused a failure MUST be added to the corpus with the fix.

#### Scenario: Crash found by the scheduled run
- **WHEN** scheduled fuzzing finds a crash
- **THEN** the job fails and publishes the reproducing input

### Requirement: Releases are built and signed in CI
A mobile release tag SHALL build, test, sign and upload both apps to TestFlight and the Google Play internal track, with signing credentials available only to that protected workflow.
Promotion beyond internal testing MUST be a manual action.

#### Scenario: Release tag
- **WHEN** a `mobile-v*` tag is pushed from a commit on `staging`
- **THEN** both stores receive a build whose version matches the tag

#### Scenario: Pull request from a fork
- **WHEN** a fork's pull request runs CI
- **THEN** no signing credential is available to it

### Requirement: Small source files and separate test files
Hand-written source and test files of the apps SHALL stay near 500 lines, and CI MUST fail a pull request that adds a hand-written file longer than 600 lines or grows one past that length.
Tests, test doubles and test fixtures MUST live in test-only files and targets, never in a file that ships in an app. Generated files are exempt from the length limit.

#### Scenario: Oversized file
- **WHEN** a pull request adds a 700-line hand-written Swift or Kotlin file, source or test
- **THEN** the layout check fails and names the file

#### Scenario: Test code in a shipped file
- **WHEN** a file in an app library target imports a test framework
- **THEN** the layout check fails and names the file

### Requirement: Both apps offer the same features
The repository SHALL hold one list of user-visible features with their state on iOS and Android, and a feature MUST exist on both platforms before either app is released with it, unless the list records an approved exception.
An exception SHALL state its reason, what the user sees instead, who approved it and when it is reviewed.

#### Scenario: Feature added to one app
- **WHEN** a pull request adds a screen to the iOS app that the feature list does not contain
- **THEN** a required check fails and names the feature

#### Scenario: Release with a gap
- **GIVEN** a feature that is done on iOS and planned on Android
- **WHEN** a release tag is pushed
- **THEN** the release stops before either app is uploaded

#### Scenario: Missing hardware
- **GIVEN** a feature that needs a depth sensor Android phones do not have
- **WHEN** the product owner approves an exception for it
- **THEN** the checks pass, and a release after the review date is refused until the exception is renewed

### Requirement: Shared behaviour is tested with the same scenarios
Both apps SHALL run the same scenario files for behaviour that their platform-free cores decide, and each app SHALL have a UI or screenshot test for every feature it offers.

#### Scenario: Feature without a screen
- **GIVEN** a feature whose scenarios pass in the Android core but which no Android screen offers
- **WHEN** it is marked done on Android
- **THEN** the feature list test fails

#### Scenario: Behaviour drifts
- **WHEN** a change makes one app answer a shared scenario differently from the expected result
- **THEN** that app's tests fail
