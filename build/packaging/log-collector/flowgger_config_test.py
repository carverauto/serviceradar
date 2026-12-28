"""Verify the native log collector launcher and its installed inputs."""

import json
import os
from pathlib import Path
import sys
import tomllib
import unittest


CONFIG_PATH = Path(sys.argv.pop(1))


class FlowggerConfigTest(unittest.TestCase):
    def test_enabled_inputs_are_packaged_and_preserved_on_upgrade(self):
        root = CONFIG_PATH.parent
        launcher = tomllib.loads((root / "log-collector.toml").read_text())
        expected = {"/etc/serviceradar/log-collector.toml"}
        inputs = {}
        for name in ("flowgger", "otel"):
            self.assertTrue(launcher[name]["enabled"])
            path = launcher[name]["config_file"]
            self.assertEqual(path, f"/etc/serviceradar/{name}.toml")
            expected.add(path)
            inputs[name] = tomllib.loads((root / Path(path).name).read_text())

        package = json.loads(os.environ["PACKAGE_MANIFEST"])
        inventory = json.loads((root.parents[1] / "components.json").read_text())
        component, = [item for item in inventory if item.get("name") == "log-collector"]
        self.assertCountEqual(package["conffiles"], expected)
        self.assertCountEqual(component["conffiles"], expected)
        self.assertCountEqual([f["dest"] for f in package["files"]], expected)
        self.assertCountEqual([f["dest"] for f in component["config_files"]], expected)
        for f in package["files"]:
            self.assertEqual(f["src"], "config/" + Path(f["dest"]).name)
            self.assertEqual(f["rpm_filetag"], "config(noreplace)")
            self.assertEqual(f["mode"], "0644")
        for f in component["config_files"]:
            self.assertEqual(f["source"], "build/packaging/log-collector/config/" + Path(f["dest"]).name)

        creds = "/etc/serviceradar/creds/nats-collector.creds"
        syslog = inputs["flowgger"]["output"]
        self.assertEqual(syslog["nats_subject"], "logs.normalized.syslog")
        self.assertEqual(syslog["nats_creds_file"], creds)
        self.assertEqual(inputs["otel"]["nats"]["logs_subject"], "logs.otel")
        self.assertEqual(inputs["otel"]["nats"]["creds_file"], creds)

    def test_rfc3164_uses_utc_by_default(self):
        with CONFIG_PATH.open("rb") as config_file:
            config = tomllib.load(config_file)

        self.assertEqual(config["input"]["rfc3164_timezone"], "UTC")


if __name__ == "__main__":
    unittest.main()
