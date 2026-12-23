"""The app asks for what it needs and nothing more."""

import os
import unittest
import xml.etree.ElementTree as ElementTree

ANDROID_NAME = "{http://schemas.android.com/apk/res/android}name"

ASKED = {
    "android.permission.INTERNET",
    "android.permission.USE_BIOMETRIC",
    # androidx.core asks for it, so that receivers it registers as not exported only take broadcasts
    # of this app on Android 12 and older. Only apps signed with the same key can hold it.
    "com.serviceradar.mobile.DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION",
}


class BundleContentTest(unittest.TestCase):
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
