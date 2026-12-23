"""The video libraries bring their decoders for every phone, and no permission of their own."""

import os
import unittest
import zipfile


APK = os.environ["APK"]


class ApkTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        with zipfile.ZipFile(APK) as apk:
            cls.sizes = {entry.filename: (entry.file_size, entry.compress_size) for entry in apk.infolist()}
            cls.manifest = apk.read("AndroidManifest.xml")
        print(f"APK {os.path.getsize(APK)} bytes")
        for name, (size, stored) in sorted(cls.sizes.items()):
            if name.startswith(("lib/", "assets/", "classes")):
                print(f"{stored:>10} of {size:>10} {name}")

    def test_the_libraries_ask_for_nothing(self):
        # The names are in the file as UTF-8 or as UTF-16.
        text = self.manifest.replace(b"\0", b"")
        self.assertIn(b"com.serviceradar.mobile.mediaonly", text)
        self.assertNotIn(b"uses-permission", text)

    def test_phones_and_emulators_get_the_live_view(self):
        for processor in ("arm64-v8a", "x86_64"):
            self.assertIn(f"lib/{processor}/libjingle_peerconnection_so.so", self.sizes)

    def test_the_licence_is_included(self):
        self.assertGreater(self.sizes["assets/media/licenses/webrtc.md"][0], 100_000)


if __name__ == "__main__":
    unittest.main()
