# ServiceRadar mobile apps

This folder is a Bazel module of its own. Run Bazel from here.

- `ios/core` and `android/core`: everything that needs no phone, once in Swift and once in Kotlin.
- `ios/app` and `android/app`: the shipped apps.
- `ios/map` and `android/map`: the map view. `map` has the files both apps contain and the test
  cases both cores must pass.
- `design`: the colours, type and sizes of both apps in `tokens.json`, and `drawings.json` with what both apps have to
  draw from the same values.
- `ios/ui` and `android/ui`: the parts that the pages share, such as the order of failure and the buttons.
- `ios/gallery` and `android/gallery`: apps that show each of these parts in every state. They are not shipped.
- `ios/mapproof` and `android/mapproof`: apps that only try out the map. They are not shipped.
- `stubserver`: a small server with invented data that behaves like an installation, for tests.

## UI tests and screenshots

The tests in `ios/app/Tests/UI` and `android/app/tests/ui` start the app in a simulator or an
emulator, sign in to the stub server through the real browser and use every screen. They have the
same steps on both. The workflows Mobile iOS and Mobile Android run them and keep the screenshots
as the artifacts `ios-<test target>` and `android-ui-tests`, in light, in dark, in the largest text and
on a tablet. Look at them after a change of a screen: a test does not notice that something is ugly.

The apps trust only what the system trusts, also in these tests. Each run makes a certificate
authority and installs it on the simulator or the emulator. Run them on nothing else.

## Try the map on a phone

MapProof draws 20,000 invented sites with clusters and names, 11 lines and 11 arcs. It needs no
sign-in and no internet connection.

Android, on a mid-range phone with USB debugging on:

```
bazel build --config=remote --remote_download_outputs=toplevel //android/mapproof:MapProof.apk
adb install -r <the path that the build printed>
```

iPhone, on a Mac with Xcode, on the oldest phone that has iOS 18:

1. In Xcode, make a development provisioning profile for `com.serviceradar.mobile.mapproof` that
   includes the phone. Save it as `ios/mapproof/development.mobileprovision`. Git ignores it.
2. Build it with `bazel build --ios_multi_cpus=arm64 //ios/mapproof:MapProof`.
3. In Xcode, open Window > Devices and Simulators, choose the phone and add the file that the build
   printed.

Then turn on airplane mode, start the app and check:

1. The whole world appears with country outlines, and circles with counts and sums.
2. Moving and zooming with two fingers stays smooth, also where many circles are.
3. Zoomed in, the circles become single sites with names. Tapping one shows its name below the map.
   Tapping a circle zooms in.
4. "Light or dark" changes the colours, and "New rows" the sites, without the map jumping.
5. After switching to another app and back, the map is still there.

Write the phone, its system version and the result in design decision D8 of the OpenSpec change
`add-dashboard-sdk-mobile-views`.

## The type of the headings

Headings and large figures are bold and narrow. On iOS they use the width axis of the system font, at the exact width
from `design/tokens.json`. The Android app contains Roboto with its width axis, because the font of the phone has none
before Android 12: 480 KB, from google/fonts, SIL Open Font License 1.1. `MODULE.bazel` has the commit and the hash, and
the licence text is in the app as `design/licenses/roboto.txt`.

## Files inside the apps for the map

| File | Source | Licence |
| --- | --- | --- |
| Glyphs of Noto Sans Regular: Latin, Greek, Cyrillic, punctuation | protomaps/basemaps-assets | SIL Open Font License 1.1 |
| Country outlines, 1:110m | Natural Earth 5.1.2 | public domain |

Together they are about 640 KB, and less in the compressed app. `map/downloads.bzl` has the exact
versions and hashes. The licence texts, and those of MapLibre, are in the apps under
`map/licenses`. Text in other scripts, such as Chinese or Arabic, has no glyphs here.

The colours are in `MapPalette`. The Android app fills it from the generated design tokens. The iOS app
uses the copies in the Swift core, which a test compares with `design/tokens.json`.

An Android app that uses `android/map` must ask for `ACCESS_NETWORK_STATE` in its own manifest, or
it crashes when the map opens. Bazel does not take permissions over from libraries.
