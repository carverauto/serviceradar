"""Each Compose collector receives just its own NATS user."""

import re
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[2]
CREDS = "/etc/serviceradar/creds"
COLLECTORS = ("bmp-collector", "flow-collector", "log-collector", "trapd")


def source(mount):
    if isinstance(mount, str):
        return mount.split(":", 1)[0]
    return mount["source"]


class CollectorCredentialsTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.compose = yaml.safe_load((ROOT / "docker-compose.yml").read_text())
        cls.services = cls.compose["services"]

    def test_credential_volumes_are_separate_and_seeded_before_startup(self):
        init = self.services["nats-config-init"]
        script = init["command"][-1]
        self.assertIn("set -e", script)
        self.assertIn("nats-config-init", self.services["nats"]["depends_on"])
        for service in COLLECTORS:
            with self.subTest(service=service):
                volume = f"nats-{service}-creds"
                self.assertIn(volume, self.compose["volumes"])
                self.assertIn(f"{volume}:/{service}-creds", init["volumes"])
                self.assertIn(
                    f"install -m 0444 {CREDS}/{service}.creds /{service}-creds/{service}.creds",
                    script,
                )
                users = {
                    name for name, cfg in self.services.items()
                    if any(source(mount) == volume for mount in cfg.get("volumes", []))
                }
                self.assertEqual(users, {service, "nats-config-init"})
                mounts = self.services[service]["volumes"]
                self.assertEqual([m for m in mounts if "creds" in str(m)],
                                 [f"{volume}:{CREDS}:ro"])
                self.assertIn("nats", self.services[service]["depends_on"])

    def test_bundled_configs_read_the_scoped_file(self):
        for config, owner in [
            ("log-collector.docker.toml", "log-collector"),
            ("flowgger.docker.toml", "log-collector"),
            ("otel.docker.toml", "log-collector"),
            ("flow-collector.docker.json", "flow-collector"),
            ("bmp-collector.docker.json", "bmp-collector"),
            ("trapd.docker.json", "trapd"),
        ]:
            with self.subTest(config=config):
                body = (ROOT / "docker/compose" / config).read_text()
                self.assertEqual(set(re.findall(r"/etc/serviceradar/creds/[\w-]+\.creds", body)),
                                 {f"{CREDS}/{owner}.creds"})

    def test_trap_inform_persistence_has_backing_storage(self):
        trap = self.services["trapd"]
        self.assertIn("trapd-data:/var/lib/serviceradar", trap["volumes"])
        self.assertIn("TRAPD_SPOOL_PERSISTENT=true", trap["environment"])

    def test_jetstream_serves_the_managed_leaf_domain(self):
        body = (ROOT / "docker/compose/nats.docker.conf").read_text()
        self.assertRegex(body, r"jetstream\s*\{\s*domain:\s*hub\s")


if __name__ == "__main__":
    unittest.main()
