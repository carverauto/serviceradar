"""Regression contracts for Compose telemetry-writer DB mTLS and alert evaluation."""

import re
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[2]


def env_map(service):
    env = service.get("environment", [])
    if isinstance(env, dict):
        return {str(k): str(v) for k, v in env.items()}
    result = {}
    for entry in env:
        key, _, value = str(entry).partition("=")
        result[key] = value
    return result


class TelemetryWriterComposeTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.compose = yaml.safe_load((ROOT / "docker-compose.yml").read_text())
        cls.services = cls.compose["services"]

    def test_telemetry_writer_uses_role_matching_db_client_cert(self):
        tw_env = env_map(self.services["telemetry-writer"])
        self.assertEqual(tw_env.get("CNPG_USERNAME"), "serviceradar_telemetry_writer")
        self.assertEqual(
            tw_env.get("CNPG_CERT_FILE"),
            "/etc/serviceradar/certs/db-telemetry-writer.pem",
        )
        self.assertEqual(
            tw_env.get("CNPG_KEY_FILE"),
            "/etc/serviceradar/certs/db-telemetry-writer-key.pem",
        )

        # Actually run generate-certs.sh and verify the generated X.509 CN matches
        # CNPG_USERNAME so PostgreSQL clientcert=verify-full succeeds.
        with tempfile.TemporaryDirectory() as tmpdir:
            proc = subprocess.run(
                ["bash", str(ROOT / "docker/compose/generate-certs.sh")],
                env={"PATH": "/usr/local/bin:/usr/bin:/bin", "CERT_DIR": tmpdir},
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)

            cert_path = Path(tmpdir) / "db-telemetry-writer.pem"
            key_path = Path(tmpdir) / "db-telemetry-writer-key.pem"
            self.assertTrue(cert_path.is_file(), "db-telemetry-writer.pem not generated")
            self.assertTrue(key_path.is_file(), "db-telemetry-writer-key.pem not generated")

            subj = subprocess.run(
                ["openssl", "x509", "-in", str(cert_path), "-noout", "-subject"],
                capture_output=True,
                text=True,
                check=True,
            ).stdout
            match = re.search(r"CN\s*=\s*([^,/\n]+)", subj)
            self.assertIsNotNone(match, f"CN not found in subject: {subj}")
            self.assertEqual(match.group(1).strip(), "serviceradar_telemetry_writer")

    def test_compose_activates_durable_alert_evaluation_by_default(self):
        core_env = env_map(self.services["core-elx"])
        web_env = env_map(self.services["web-ng"])

        self.assertEqual(
            core_env.get("SERVICERADAR_ALERT_EVALUATION_MODE"),
            "${SERVICERADAR_ALERT_EVALUATION_MODE:-active}",
        )
        self.assertEqual(
            web_env.get("SERVICERADAR_ALERT_EVALUATION_MODE"),
            "${SERVICERADAR_ALERT_EVALUATION_MODE:-active}",
        )
        self.assertEqual(core_env.get("OBAN_QUEUE_ALERTS"), "${OBAN_QUEUE_ALERTS:-1}")


if __name__ == "__main__":
    unittest.main()
