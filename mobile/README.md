# ServiceRadar mobile apps

This folder is a Bazel module of its own. Run Bazel from here.

- `ios/core` and `android/core`: everything that needs no phone, once in Swift and once in Kotlin.
- `ios/app` and `android/app`: the shipped apps.
- `stubserver`: a small server with invented data that behaves like an installation, for tests.

## UI tests and screenshots

The tests in `ios/app/Tests/UI` and `android/app/tests/ui` start the app in a simulator or an
emulator, sign in to the stub server through the real browser and use every screen. They have the
same steps on both. The workflows Mobile iOS and Mobile Android run them and keep the screenshots
as the artifacts `ios-<test target>` and `android-ui-tests`, in light, in dark, in the largest text and
on a tablet. Look at them after a change of a screen: a test does not notice that something is ugly.

The apps trust only what the system trusts, also in these tests. Each run makes a certificate
authority and installs it on the simulator or the emulator. Run them on nothing else.
