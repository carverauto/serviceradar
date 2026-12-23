"""The app contains everything a map loads by name, and asks for what it needs and nothing more."""

import json
import os
import re
import unittest
import zipfile


class BundleContentTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        with zipfile.ZipFile(os.environ["BUNDLE"]) as bundle:
            cls.sizes = {entry.filename: entry.file_size for entry in bundle.infolist()}
            cls.manifest = bundle.read("base/manifest/AndroidManifest.xml")
            cls.countries = json.loads(bundle.read("base/assets/map/countries.geojson"))

    def test_the_map_files_and_their_licences_are_where_the_app_looks_for_them(self):
        self.assertGreater(len(self.countries["features"]), 150)
        self.assertGreater(self.sizes["base/assets/map/glyphs/NotoSans-Regular/0-255.pbf"], 10_000)
        for licence in ("maplibre-android.md", "natural-earth.md", "noto-sans.txt"):
            self.assertIn(f"base/assets/map/licenses/{licence}", self.sizes)

    def test_phones_get_both_render_engines_and_live_video(self):
        for library in ("libmaplibre.so", "libmaplibre-opengl.so", "libjingle_peerconnection_so.so"):
            self.assertIn(f"base/lib/arm64-v8a/{library}", self.sizes)

    def test_the_app_asks_only_for_the_network_and_the_app_lock(self):
        # Bazel leaves out what libraries ask for, and MapLibre crashes at the start without ACCESS_NETWORK_STATE.
        asked = set(re.findall(rb"uses-permission.*?android\.permission\.([A-Z_]+)", self.manifest, re.DOTALL))
        self.assertEqual({b"INTERNET", b"ACCESS_NETWORK_STATE", b"USE_BIOMETRIC"}, asked)


if __name__ == "__main__":
    unittest.main()
