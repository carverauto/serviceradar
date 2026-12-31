# ServiceRadar Mobile Store Release Guide

This directory contains public-safe App Store / TestFlight and Google Play
Store metadata templates and release packaging instructions for
`mobile/flutter` (`com.serviceradar.mobile`).

Never commit signing certificates, `.p12`, `.mobileprovision`, `.jks`/`.keystore`,
`key.properties`, `ExportOptions.plist`, `LocalSigning.xcconfig`, or real Apple
Team IDs to git.

## Identifiers & Compliance

- **Bundle ID / Application ID**: `com.serviceradar.mobile`
- [Store privacy policy URL](./metadata/en-US/privacy_url.txt)
- **iOS Export Compliance**: `ITSAppUsesNonExemptEncryption` is set to `true` in
  `ios/Runner/Info.plist`. The encryption inventory is:
  - OS-provided HTTPS/TLS for API, authentication and HLS requests;
  - Keychain storage for credentials;
  - live camera WebRTC sessions, which use DTLS-SRTP from the bundled
    `flutter_webrtc` / WebRTC (BoringSSL) library rather than the encryption
    built into iOS.

  All algorithms are standard (no proprietary cryptography). Because WebRTC
  ships its own implementation, answer App Store Connect's export compliance
  questions accordingly ("standard encryption algorithms instead of, or in
  addition to, Apple's operating system") and complete any required export
  documentation, such as the U.S. annual self-classification report, before
  distribution.
- **iOS Background Modes**: `audio` is declared in `ios/Runner/Info.plist`
  solely to satisfy Apple Picture-in-Picture background playback requirements.
  See [Camera playback](../README.md#camera-playback) for live audio and
  App Lock behavior.

## QR scanner privacy and distribution

On Android and iOS, camera permission is requested for setup only after
the user chooses **Scan a code**. The scanner reads QR codes on the device.
It uses only the luminance plane of the preview, with audio disabled. It
neither saves nor uploads images. The code supplies only the installation
address. The user reviews it before connecting. Manual entry works without
camera access. The iOS camera usage description also covers FieldSurvey.

For store privacy disclosures, distinguish this on-device preview from
streaming a monitored camera or uploading FieldSurvey content. **Copy link**
writes the dashboard URL and any applicable folder to the system clipboard
only on request. The link can reveal a private host or dashboard name.

The camera package supports Android API 24 and later and iOS 13 and later.
The Dart ZXing decoder ships with the application and requires no network,
Play Services or downloaded recognition model. Verify camera permission,
denial, backgrounding and the permission explanation on release devices.

## iOS (TestFlight / App Store Connect)

1. Copy `ios/ExportOptions.plist.template` to `ios/ExportOptions.plist`
   (gitignored) and set your Apple Developer Team ID in `teamID`.
2. Optionally create `ios/Flutter/LocalSigning.xcconfig` (gitignored):
   ```xcconfig
   DEVELOPMENT_TEAM = YOUR_APPLE_TEAM_ID
   ```
   Or pass `DEVELOPMENT_TEAM=...` on the `xcodebuild` command line. Do not
   select a team in Xcode's Signing & Capabilities UI: it writes the team into
   the tracked Runner project.
3. Build the release archive and IPA:
   ```bash
   cd mobile/flutter
   flutter pub get --enforce-lockfile
   flutter build ipa --release --export-options-plist=ios/ExportOptions.plist
   ```
4. Upload `build/ios/ipa/*.ipa` to App Store Connect / TestFlight using Apple
   Transporter or `xcrun altool`.

## Android (Google Play Store)

Use the build JDK selected in the [Mobile Flutter workflow](../../../.github/workflows/mobile-flutter.yml)
so CameraX lint can run. Keep the app's [Java and Kotlin targets](../android/app/build.gradle.kts)
unchanged.

1. Create an upload keystore outside the repository (or in a gitignored path)
   and either:
   - Copy `android/key.properties.template` to `android/key.properties`
     (gitignored) and fill in your keystore path, alias, and passwords; OR
   - Export `SERVICERADAR_ANDROID_KEYSTORE_PATH`,
     `SERVICERADAR_ANDROID_KEYSTORE_PASSWORD`,
     `SERVICERADAR_ANDROID_KEYSTORE_KEY_ALIAS`, and
     `SERVICERADAR_ANDROID_KEYSTORE_KEY_PASSWORD`.
2. Build the store bundle. Release builds fail closed when signing credentials
   are missing; there is no debug-key fallback (debug builds keep the standard
   debug signing):
   ```bash
   cd mobile/flutter
   flutter pub get --enforce-lockfile
   flutter build appbundle --release
   ```
3. Upload `build/app/outputs/bundle/release/app-release.aab` to Google Play
   Console (Internal Testing / Production).

## Attributions

See [Attributions](./metadata/en-US/attributions.md) for bundled third-party font, icon,
and map data attributions.
