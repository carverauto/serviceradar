## 1. Contract
- [ ] 1.1 Write the bundle, stream, frame, geometry, Sidekick and capability contract.
- [ ] 1.2 Synthetic vectors read by Swift, Rust (Sidekick) and Elixir (ingest) tests.
- [ ] 1.3 Server accepts and reviews a survey with no room geometry.
- [ ] 1.4 Kotlin decode test of the vectors, to prove the contract without Apple code.

## 2. Move
- [ ] 2.1 Survey core library, tests on Linux; relocate the Arrow package and its regression tests.
- [ ] 2.2 iOS capture and Sidekick modules; split the eight app files over 500 lines (`SignalMapView`, `ContentView`, `HomeShellView`, `SidekickClient`, `SidekickRelay`, `CompositeSurveyView`, `RealWiFiScanner`, `SettingsView`) by responsibility.
- [ ] 2.3 App session for uploads; delete password storage and the password grant.
- [ ] 2.4 Remove hard-coded device values and unused radio scanning with its permissions.
- [ ] 2.5 Restyle to the app's design system; show the entry only on supported devices.
- [ ] 2.6 Feature list entries with the approved Android exception and its review date (see `add-mobile-app-foundation`, design D11).
- [ ] 2.7 Export from the standalone app and import into the new one.

## 3. Tests
- [ ] 3.1 Property tests: bundles and streams round-trip; interpolation stays within the range of its samples; interrupted uploads resume without loss or duplication.
- [ ] 3.2 Fuzz Arrow and Sidekick message decoding.
- [ ] 3.3 Physical iPhone, Sidekick and backend survey, covering the open smoke tests of the two related changes.

## 4. Retire
- [ ] 4.1 Remove the standalone app and Xcode project after 3.3 passes; update docs and path filters.
