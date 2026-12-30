"""Verify the downloadable bytes without requiring a Docker daemon in RBE."""

import base64
import os
import subprocess
import sys
import tarfile
import tempfile
import unittest
from pathlib import Path

import yaml


class ReleaseArchiveTest(unittest.TestCase):
    def test_gateway_artifact_client_matches_datasvc_mtls_listener(self):
        with tarfile.open(archive_path, "r:gz") as archive:
            project = yaml.safe_load(archive.extractfile("serviceradar/docker-compose.yml"))
            datasvc = yaml.safe_load(archive.extractfile("serviceradar/docker/compose/datasvc.mtls.json"))

        gateway = project["services"]["agent-gateway"]
        env = dict(entry.split("=", 1) for entry in gateway["environment"])
        security = datasvc["security"]
        self.assertEqual(security["mode"], "mtls")
        self.assertEqual(env.get("DATASVC_SEC_MODE"), security["mode"])
        self.assertEqual(env["DATASVC_HOST"], "datasvc")
        self.assertEqual(env["DATASVC_PORT"], datasvc["listen_addr"].rsplit(":", 1)[1])
        self.assertEqual(env["DATASVC_SERVER_NAME"], security["server_name"])
        self.assertEqual(env["DATASVC_CERT_NAME"], "gateway")
        self.assertIn(f"cert-data:{env['DATASVC_CERT_DIR']}:ro", gateway["volumes"])

    def test_enrollment_signing_key_survives_bootstrap_and_only_web_reads_it(self):
        with tarfile.open(archive_path, "r:gz") as archive:
            project = yaml.safe_load(archive.extractfile("serviceradar/docker-compose.yml"))
            bootstrap = archive.extractfile("serviceradar/docker/compose/bootstrap-admin.sh").read()

        services = project["services"]
        web = services["web-ng"]
        env = dict(entry.split("=", 1) for entry in web["environment"])
        setting = "SERVICERADAR_ONBOARDING_TOKEN_PRIVATE_KEY_FILE"
        self.assertIn(setting, env.keys())
        key_path = Path(env[setting])
        self.assertEqual(web["depends_on"]["config-updater"]["condition"], "service_completed_successfully")
        mounts = {
            name: mount
            for name, service in services.items()
            for mount in service.get("volumes", [])
            if isinstance(mount, str) and mount.startswith("onboarding-signing:")
        }
        self.assertEqual(
            mounts,
            {
                "config-updater": f"onboarding-signing:{key_path.parent}",
                "web-ng": f"onboarding-signing:{key_path.parent}:ro",
            },
        )

        # Run the packaged bootstrap twice with its container paths relocated
        # to an empty sandbox and ownership set to the current test user.
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            key = root / key_path.relative_to("/etc/serviceradar")
            script = bootstrap.replace(b"/etc/serviceradar/", b"./")
            first = None
            for _ in range(2):
                result = subprocess.run(
                    ["sh"],
                    cwd=root,
                    input=script,
                    capture_output=True,
                    check=True,
                    env={
                        "PATH": os.environ["PATH"],
                        "SERVICERADAR_UID": str(os.getuid()),
                        "SERVICERADAR_GID": str(os.getgid()),
                    },
                )
                seed = key.read_bytes()
                self.assertEqual(len(base64.b64decode(seed, validate=True)), 32)
                self.assertEqual(key.stat().st_mode & 0o777, 0o600)
                self.assertFalse(seed in result.stdout or seed in result.stderr)
                if first is None:
                    first = seed
                else:
                    self.assertTrue(seed == first, "bootstrap rotated the signing key")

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
            # A root extraction restores numeric owners. The published web-ng,
            # core, datasvc and log-collector images run as UID 10001.
            for directory in ("logs", "docker/compose/rules/device-enrichment"):
                with self.subTest(directory=directory):
                    member = members["serviceradar/" + directory]
                    self.assertEqual((member.uid, member.gid), (10001, 10001))
                    self.assertEqual(member.mode & 0o777, 0o750)
            seed = members["serviceradar/docker/compose/creds"]
            self.assertEqual(seed.uid, 0)
            self.assertFalse(seed.mode & 0o022)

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
