"""Verify the native log collector launcher and its container config inputs."""

from pathlib import Path
import sys
import tomllib
import unittest


CONFIG_PATH = Path(sys.argv.pop(1))


class FlowggerConfigTest(unittest.TestCase):
    def test_enabled_inputs_reference_shipped_configs(self):
        root = CONFIG_PATH.parent
        launcher = tomllib.loads((root / "log-collector.toml").read_text())
        inputs = {}
        for name in ("flowgger", "otel"):
            self.assertTrue(launcher[name]["enabled"])
            path = launcher[name]["config_file"]
            self.assertEqual(path, f"/etc/serviceradar/{name}.toml")
            inputs[name] = tomllib.loads((root / Path(path).name).read_text())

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
