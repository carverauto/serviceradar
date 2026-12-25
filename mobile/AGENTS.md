# Mobile apps: rules for people and agents

The iOS and Android apps offer the same features and say the same things. Layout and system
controls follow each platform.

- **Every feature is in `features.json`**, with its state on each app. A new screen or action needs
  an entry there and a case in the `Feature` enum of its app
  (`ios/appmodel/Sources/Feature.swift`, `android/appmodel/src/Feature.kt`).
- **`done` needs proof**: the scenarios pass, and a UI or screenshot test shows the feature in the
  app. Until then the state is `planned` with an issue number, and the case is in
  `Feature.unreleased`.
- **An `exception` needs the product owner.** Link their comment in `approval`. Never write or
  assume an approval: use `exception_pending`, which no release accepts.
- **Behaviour of the shared models gets a scenario** in `../contracts/mobile/scenarios/`. An app plays
  the scenarios of every feature in its `Feature` enum. Change a scenario only when the decided behaviour changes, never to make one app pass.
- **Change both apps in one pull request.** One that changes the shipped code of one app only
  updates `features.json`, or has this line in the message of every such commit:

      Mobile-Parity: ios-only <reason>

  or `android-only`. Give the real reason, such as a crash in one platform's API. A merge commit needs
  the line only when somebody resolved a conflict in that code or changed it while merging.

No CI check builds or tests these two apps. Run the checks in `parity/` by hand when you change one:

- `bazel test --config=remote //parity/... //ios/appmodel/... //android/appmodel/...` compares the
  list with both apps and plays the scenarios.
- `//parity:pull_request_check` compares the commits of a branch with the rule for one app only.
- `//parity:release_check` runs before a release. It refuses gaps, overdue reviews and approvals the
  product owner did not write.

The last two are `bazel run` targets built for Linux, so with `--config=remote` they do not start on
a Mac.
