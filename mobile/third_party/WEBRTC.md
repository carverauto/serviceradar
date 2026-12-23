# WebRTC in the camera live view

Both apps use **GetStream/webrtc 156.0.10** (17 December 2026), one release with a library for each platform.
`MODULE.bazel` pins the files by SHA-256. Compared on 22 December 2026:

| Project | Latest release | iOS | Android | Decision |
| --- | --- | --- | --- | --- |
| [GetStream/webrtc](https://github.com/GetStream/webrtc/releases/tag/156.0.10) | 156.0.10 | xcframework, 48 MB | AAR, 54 MB | chosen |
| [webrtc-sdk](https://github.com/webrtc-sdk) | 150.7871.10 | xcframework, 687 MB with debug symbols | AAR, 49 MB | older base |
| [LiveKit](https://github.com/livekit/webrtc-xcframework) | 150.7871.10 | 687 MB, renamed classes | published by webrtc-sdk | older base |
| [stasel/WebRTC](https://github.com/stasel/WebRTC) | 159.0.0 | xcframework, 46 MB | none | iOS only |

Security fixes decided it. 156.0.10 is made from the tip of WebRTC's branch for Chrome 156, which is also the
revision in Chrome's current Extended Stable release. For the M150 builds we found no sign, in the commit titles, of
the later upstream fixes to that branch.

## What is in it

- iOS: arm64, and arm64 and x86_64 for the simulator; from iOS 13. The library for phones is 13.0 MB. The archive's
  Mac libraries are not used.
- Android: from API 21, with 16 KB pages. Uncompressed: arm64 13.4 MB, armv7 7.5 MB, x86_64 17.5 MB. A phone gets
  only its own from the store.
- The AAR asks for no permission. `//android/media:apk_test` checks the merged manifest of an app with only our
  media library, Media3 included.
- H.264 is decoded by the phone's hardware: VideoToolbox on iOS, MediaCodec on Android with the system's software
  decoder behind it.
- An audio module is part of the library and cannot be left out. It opens a speaker or microphone only for a
  negotiated audio line, and `LiveViewer` accepts none. In 156.0.10, an audio device of our own passed to the iOS
  factory would be ignored.

## H.265

Live viewers never get it today. The relay sends one H.264 video track, and the agent refuses cameras without H.264
(`camera_relay/pipeline.ex`, `camera_relay_rtsp.go`). The library could receive H.265: iOS has a decoder for it, and
Android uses the phone's, if it has one. Neither was tried.

## Licences

WebRTC is under BSD-3-Clause. `LICENSE.md` of the release has its text and those of the libraries
inside; both apps contain it as `media/licenses/webrtc.md`. The release's list of Android components also names
cpu_features, jni_zero, kotlin_stdlib and libunwind, which `LICENSE.md` does not. Media3, which plays recordings on
Android, is under Apache-2.0.

## Updating

Take the iOS and Android files of one release, check them with `gh attestation verify <file> -R GetStream/webrtc`,
and change the version and the three hashes in `MODULE.bazel`. Then build `//android/media/...`, and the iOS targets
of `.github/workflows/mobile-ios.yml` on a Mac.
