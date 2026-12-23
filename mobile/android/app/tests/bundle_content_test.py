"""The app contains everything a map loads by name, and asks for what it needs and nothing more."""

import json
import os
import unittest
import xml.etree.ElementTree as ElementTree
import zipfile

ANDROID_NAME = "{http://schemas.android.com/apk/res/android}name"

ASKED = {
    "android.permission.INTERNET",
    # Bazel leaves out what libraries ask for, and MapLibre crashes at the start without it.
    "android.permission.ACCESS_NETWORK_STATE",
    "android.permission.USE_BIOMETRIC",
    # androidx.core asks for it, so that receivers it registers as not exported only take broadcasts
    # of this app on Android 12 and older. Only apps signed with the same key can hold it.
    "com.serviceradar.mobile.DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION",
}


class BundleContentTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        with zipfile.ZipFile(os.environ["BUNDLE"]) as bundle:
            cls.sizes = {entry.filename: entry.file_size for entry in bundle.infolist()}
            cls.countries = json.loads(bundle.read("base/assets/map/countries.geojson"))

    def test_the_map_files_and_their_licences_are_where_the_app_looks_for_them(self):
        self.assertGreater(len(self.countries["features"]), 150)
        self.assertGreater(self.sizes["base/assets/map/glyphs/NotoSans-Regular/0-255.pbf"], 10_000)
        for licence in ("maplibre-android.md", "natural-earth.md", "noto-sans.txt"):
            self.assertIn(f"base/assets/map/licenses/{licence}", self.sizes)

    def test_the_headings_have_their_font_with_its_licence(self):
        self.assertGreater(self.sizes["base/res/font/roboto.ttf"], 100_000)
        self.assertIn("base/assets/design/licenses/roboto.txt", self.sizes)

    def test_phones_get_both_render_engines_and_live_video(self):
        for library in ("libmaplibre.so", "libmaplibre-opengl.so", "libjingle_peerconnection_so.so"):
            self.assertIn(f"base/lib/arm64-v8a/{library}", self.sizes)

    def test_the_app_asks_only_for_the_network_and_the_app_lock(self):
        manifest = ElementTree.parse(os.environ["MANIFEST"]).getroot()
        asked = {
            element.get(ANDROID_NAME)
            for element in manifest
            if element.tag in ("uses-permission", "uses-permission-sdk-23")
        }
        self.assertEqual(ASKED, asked)


if __name__ == "__main__":
    unittest.main()
