"""The app asks for what it needs and nothing more."""

import os
import re
import unittest
import zipfile


class BundleContentTest(unittest.TestCase):
    def test_the_app_asks_only_for_the_network_and_the_app_lock(self):
        with zipfile.ZipFile(os.environ["BUNDLE"]) as bundle:
            manifest = bundle.read("base/manifest/AndroidManifest.xml")
        asked = set(re.findall(rb"uses-permission.*?android\.permission\.([A-Z_]+)", manifest, re.DOTALL))
        self.assertEqual({b"INTERNET", b"USE_BIOMETRIC"}, asked)


if __name__ == "__main__":
    unittest.main()
