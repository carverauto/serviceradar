"""The app contains everything the map loads by name, and asks for nothing it does not need."""

import json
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
            cls.countries = json.loads(apk.read("assets/map/countries.geojson"))
        print(f"APK {os.path.getsize(APK)} bytes")
        for name, (size, stored) in sorted(cls.sizes.items()):
            if name.startswith(("lib/", "assets/")):
                print(f"{stored:>10} of {size:>10} {name}")

    def test_the_map_files_are_where_the_style_looks_for_them(self):
        self.assertGreater(len(self.countries["features"]), 150)
        # Basic Latin and punctuation; without them no label appears.
        for glyphs in ("0-255", "8192-8447"):
            self.assertGreater(self.sizes[f"assets/map/glyphs/NotoSans-Regular/{glyphs}.pbf"][0], 10_000)

    def test_the_licences_are_included(self):
        names = {name.removeprefix("assets/map/licenses/") for name in self.sizes if "map/licenses/" in name}
        self.assertEqual({"maplibre-android.md", "natural-earth.md", "noto-sans.txt"}, names)

    def test_phones_get_both_render_engines(self):
        for engine in ("libmaplibre.so", "libmaplibre-opengl.so"):
            self.assertIn(f"lib/arm64-v8a/{engine}", self.sizes)

    def test_the_app_asks_only_for_what_the_map_needs(self):
        # Bazel leaves out what libraries ask for, and MapLibre crashes at the start without this one.
        self.assertTrue(self.asks_for("ACCESS_NETWORK_STATE"))
        for permission in ("ACCESS_COARSE_LOCATION", "ACCESS_FINE_LOCATION", "ACCESS_WIFI_STATE", "INTERNET"):
            with self.subTest(permission=permission):
                self.assertFalse(self.asks_for(permission))

    def asks_for(self, permission: str) -> bool:
        name = f"android.permission.{permission}"
        return any(name.encode(encoding) in self.manifest for encoding in ("utf-8", "utf-16-le"))


if __name__ == "__main__":
    unittest.main()
