"""mobile/features.json is complete, and matches the features both apps are compiled with."""

import json
import os
from pathlib import Path
import subprocess
import unittest

import feature_list


class FeaturesTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.document = json.loads(Path(os.environ["FEATURES"]).read_text(encoding="utf-8"))

    def test_the_list_is_complete(self):
        contracts = Path(os.environ["CONTRACTS_BUILD_FILE"]).parent
        scenarios = {path.name for path in (contracts / "scenarios").glob("*.json")}
        mobile = Path(os.environ["SOURCES_BUILD_FILE"]).parent
        sources = {path.relative_to(mobile).as_posix() for path in mobile.rglob("*")}
        self.assertTrue(scenarios)
        self.assertEqual([], feature_list.shape_problems(self.document, scenarios, sources))

    def test_every_scenario_ends_with_a_check(self):
        # Nothing would notice what an app does after the last one.
        for path in (Path(os.environ["CONTRACTS_BUILD_FILE"]).parent / "scenarios").glob("*.json"):
            with self.subTest(scenario=path.name):
                steps = json.loads(path.read_text(encoding="utf-8"))["steps"]
                self.assertTrue(steps[-1].get("expect"))

    def test_the_apps_match_the_list(self):
        for platform, variable in (("ios", "IOS_FEATURES"), ("android", "ANDROID_FEATURES")):
            with self.subTest(platform=platform):
                printed = subprocess.run([os.environ[variable]], check=True, stdout=subprocess.PIPE).stdout
                app = json.loads(printed)
                self.assertTrue(app["features"])
                self.assertEqual(
                    [], feature_list.code_problems(self.document, platform, app["features"], app["unreleased"])
                )


if __name__ == "__main__":
    unittest.main()
