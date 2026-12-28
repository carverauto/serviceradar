"""Verify the downloadable bytes without requiring a Docker daemon in RBE."""

import sys
import tarfile
import unittest
from pathlib import Path

import yaml


class ReleaseArchiveTest(unittest.TestCase):
    def test_standalone_project(self):
        with tarfile.open(archive_path, "r:gz") as archive:
            members = {entry.name: entry for entry in archive}
            self.assertEqual(len(members), len(archive.getmembers()))
            for name, entry in members.items():
                self.assertTrue(name.startswith("serviceradar/"), name)
                self.assertNotIn("..", Path(name).parts)
                self.assertTrue(entry.isfile() or entry.isdir(), name)
                self.assertNotIn(Path(name).name, (".env", ".gitkeep"))
                self.assertFalse(name.endswith((".key", ".creds", ".pem")), name)
            project = yaml.safe_load(archive.extractfile("serviceradar/docker-compose.yml"))
            self.assertEqual(project["name"], "serviceradar")
            self.assertTrue(archive.extractfile("serviceradar/README.md").read().strip())
            self.assertIn("serviceradar/.env.example", members)
            for directory in ("logs", "docker/compose/creds", "docker/compose/rules/device-enrichment"):
                prefix = "serviceradar/" + directory
                self.assertTrue(members[prefix].isdir())
                self.assertFalse(any(path.startswith(prefix + "/") for path in members))
            services = project["services"]
            for name in ("agent", "agent-gateway", "core-elx", "web-ng", "log-collector"):
                self.assertNotIn("profiles", services[name])
                self.assertEqual(services[name]["image"], f"ghcr.io/carverauto/serviceradar-{name}:v{version}")
            for name, service in services.items():
                self.assertNotIn("build", service, name)
                self.assertNotIn(":latest", service["image"], name)
                for mount in service.get("volumes", []):
                    if isinstance(mount, str) and mount.startswith("./"):
                        source = mount.split(":")[0][2:]
                        self.assertIn("serviceradar/" + source, members, name)
            self.assertIn("serviceradar/docker/compose/profiles/small.env", members)
            self.assertTrue(members["serviceradar/docker/compose/bootstrap-admin.sh"].mode & 0o111)


if __name__ == "__main__":
    archive_path, version_path = sys.argv[1:]
    version = Path(version_path).read_text().strip()
    unittest.main(argv=sys.argv[:1])
