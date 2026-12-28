"""Each Compose collector receives just its own NATS user."""

import json
import os
import stat
import subprocess
import tempfile
import tomllib
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[2]
CREDS = "/etc/serviceradar/creds"
COLLECTORS = ("bmp-collector", "flow-collector", "log-collector", "trapd")


def parse_mount(mount):
    if isinstance(mount, str):
        parts = []
        current = []
        depth = 0
        for ch in mount:
            if ch == "{":
                depth += 1
            elif ch == "}" and depth > 0:
                depth -= 1
            if ch == ":" and depth == 0:
                parts.append("".join(current))
                current = []
            else:
                current.append(ch)
        parts.append("".join(current))
        mode = parts[2] if len(parts) > 2 else ""
        return parts[0], parts[1], mode
    return mount["source"], mount["target"], "ro" if mount.get("read_only") else ""


def source(mount):
    return parse_mount(mount)[0]


def run_init_script(init_service, *, omit_creds=()):
    tmp = tempfile.TemporaryDirectory()
    root = Path(tmp.name)
    volumes = {}
    target_map = []
    for index, mount in enumerate(init_service["volumes"]):
        src, target, _mode = parse_mount(mount)
        vol_dir = root / f"vol_{index}"
        vol_dir.mkdir(parents=True, exist_ok=True)
        volumes[src] = vol_dir
        target_map.append((target, str(vol_dir)))

    creds_src = next(
        src for mount in init_service["volumes"]
        for src, target, _ in [parse_mount(mount)]
        if target == CREDS
    )
    creds_dir = volumes[creds_src]
    (creds_dir / "jwt").mkdir(exist_ok=True)
    (creds_dir / "jwt" / "acct.jwt").write_text("synthetic-account-jwt\n")
    (creds_dir / "system.jwt").write_text("synthetic-system-jwt\n")
    (creds_dir / "system_account.pub").write_text("ASYSTESTACCOUNTKEY\n")

    expected_creds = {}
    for name in ("platform", "core", *COLLECTORS):
        filename = f"{name}.creds"
        if filename in omit_creds:
            continue
        content = f"synthetic-creds-for-{name}\n"
        (creds_dir / filename).write_text(content)
        expected_creds[name] = content

    script = init_service["command"][-1].replace("$$", "$")
    for target, host_dir in sorted(target_map, key=lambda pair: len(pair[0]), reverse=True):
        script = script.replace(target, host_dir)

    proc = subprocess.run(
        ["sh", "-c", script],
        capture_output=True,
        text=True,
        check=False,
    )
    return tmp, proc, volumes, expected_creds


class CollectorCredentialsTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.compose = yaml.safe_load((ROOT / "docker-compose.yml").read_text())
        cls.services = cls.compose["services"]

    def test_init_seeds_isolated_volumes_and_fails_fast_on_missing_cred(self):
        init = self.services["nats-config-init"]
        self.assertIn("nats-config-init", self.services["nats"]["depends_on"])

        tmp, proc, volumes, expected = run_init_script(init)
        self.addCleanup(tmp.cleanup)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(
            (volumes["nats-data"] / "jwt" / "ASYSTESTACCOUNTKEY.jwt").read_text(),
            "synthetic-system-jwt\n",
        )
        self.assertEqual(
            (volumes["nats-platform-creds"] / "platform.creds").read_text(),
            expected["platform"],
        )
        self.assertEqual(sorted(os.listdir(volumes["nats-platform-creds"])), ["platform.creds"])
        self.assertEqual(sorted(os.listdir(volumes["nats-core-creds"])), ["core.creds"])
        core_cred = volumes["nats-core-creds"] / "core.creds"
        self.assertEqual(core_cred.read_text(), expected["core"])
        self.assertEqual(stat.S_IMODE(core_cred.stat().st_mode), 0o444)

        core_users = {
            name for name, cfg in self.services.items()
            if any(source(mount) == "nats-core-creds" for mount in cfg.get("volumes", []))
        }
        self.assertEqual(core_users, {"core-elx", "nats-config-init"})
        self.assertIn(
            f"NATS_CREDS_FILE={CREDS}/core.creds",
            self.services["core-elx"]["environment"],
        )
        self.assertIn(
            f"NATS_CREDS_FILE={CREDS}/platform.creds",
            self.services["web-ng"]["environment"],
        )
        self.assertEqual(
            [
                m
                for m in self.services["web-ng"]["volumes"]
                if "nats-" in str(m) or parse_mount(m)[1] == CREDS
            ],
            [f"nats-platform-creds:{CREDS}:ro"],
        )

        for service in COLLECTORS:
            with self.subTest(service=service):
                volume = f"nats-{service}-creds"
                self.assertIn(volume, self.compose["volumes"])
                vol_dir = volumes[volume]
                self.assertEqual(sorted(os.listdir(vol_dir)), [f"{service}.creds"])
                cred_path = vol_dir / f"{service}.creds"
                self.assertEqual(cred_path.read_text(), expected[service])
                self.assertEqual(stat.S_IMODE(cred_path.stat().st_mode), 0o444)

                users = {
                    name for name, cfg in self.services.items()
                    if any(source(mount) == volume for mount in cfg.get("volumes", []))
                }
                self.assertEqual(users, {service, "nats-config-init"})
                mounts = self.services[service]["volumes"]
                self.assertEqual(
                    [m for m in mounts if "creds" in str(m)],
                    [f"{volume}:{CREDS}:ro"],
                )
                self.assertIn("nats", self.services[service]["depends_on"])

        for missing_cred in ("trapd.creds", "core.creds"):
            fail_tmp, fail_proc, _volumes, _expected = run_init_script(
                init, omit_creds=(missing_cred,)
            )
            self.addCleanup(fail_tmp.cleanup)
            self.assertNotEqual(fail_proc.returncode, 0)

    def test_bundled_configs_resolve_each_service_credential_in_its_mounted_volume(self):
        tmp, proc, volumes, expected = run_init_script(self.services["nats-config-init"])
        self.addCleanup(tmp.cleanup)
        self.assertEqual(proc.returncode, 0, proc.stderr)

        parsed_configs = [
            (
                "log-collector",
                "log-collector.docker.toml",
                lambda raw: tomllib.loads(raw)["rules"]["nats"]["creds_file"],
            ),
            (
                "log-collector",
                "flowgger.docker.toml",
                lambda raw: tomllib.loads(raw)["output"]["nats_creds_file"],
            ),
            (
                "log-collector",
                "otel.docker.toml",
                lambda raw: tomllib.loads(raw)["nats"]["creds_file"],
            ),
            (
                "flow-collector",
                "flow-collector.docker.json",
                lambda raw: json.loads(raw)["nats_creds_file"],
            ),
            (
                "bmp-collector",
                "bmp-collector.docker.json",
                lambda raw: json.loads(raw)["nats_creds_file"],
            ),
            (
                "trapd",
                "trapd.docker.json",
                lambda raw: json.loads(raw)["nats_creds_file"],
            ),
        ]

        for service, config, extract_creds_path in parsed_configs:
            with self.subTest(service=service, config=config):
                creds_path = extract_creds_path((ROOT / "docker/compose" / config).read_text())
                self.assertEqual(creds_path, f"{CREDS}/{service}.creds")
                mounted_src = next(
                    src for mount in self.services[service]["volumes"]
                    for src, target, mode in [parse_mount(mount)]
                    if target == CREDS and mode == "ro"
                )
                relative = Path(creds_path).relative_to(CREDS)
                host_file = volumes[mounted_src] / relative
                self.assertTrue(host_file.is_file())
                self.assertEqual(host_file.read_text(), expected[service])

    def test_trap_inform_persistence_has_backing_storage(self):
        trap = self.services["trapd"]
        self.assertIn("trapd-data:/var/lib/serviceradar", trap["volumes"])
        self.assertIn("TRAPD_SPOOL_PERSISTENT=true", trap["environment"])


if __name__ == "__main__":
    unittest.main()
