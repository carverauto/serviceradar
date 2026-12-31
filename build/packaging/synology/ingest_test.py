"""Exercise DSM listeners and agent releases in generated SPKs."""

import gzip
import hashlib
import io
import ipaddress
import json
import os
import subprocess
import sys
import tarfile
import tempfile
import tomllib
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest.mock import patch

import yaml

from build.packaging.synology import spk

# Construct a synthetic unicast address inside the first RFC 1918 block.
LAN = str(ipaddress.IPv4Network("10.0.0.0/8")[17])
LOCAL = {"caddy": ["127.0.0.1:18080:80"]}
SYSLOG = [f"{LAN}:5514:1514/tcp", f"{LAN}:5514:1514/udp"]
OTLP = [f"{LAN}:14317:4317/tcp"]
TRAPS = [f"{LAN}:1162:1162/udp"]
RELEASE_KEY = "SERVICERADAR_AGENT_RELEASE_PUBLIC_KEY"
GATEWAY_SETTINGS = [
    "DATASVC_HOST=datasvc",
    "DATASVC_PORT=50057",
    "DATASVC_SEC_MODE=mtls",
    "DATASVC_CERT_DIR=/etc/serviceradar/certs",
    "DATASVC_CERT_NAME=gateway",
    "DATASVC_SERVER_NAME=datasvc.serviceradar",
]


class IngestPackageTest(unittest.TestCase):
    def build(self, *args, source=None, error=None):
        with tempfile.TemporaryDirectory() as tmp:
            archive = Path(tmp) / f"serviceradar-compose-{version}.tar.gz"
            data = release if source is None else source
            archive.write_bytes(data)
            archive.with_suffix(".gz.sha256").write_text(f"{hashlib.sha256(data).hexdigest()}  {archive.name}\n")
            output = Path(tmp) / f"ServiceRadar-{version}-0001.spk"
            stderr = io.StringIO()
            with patch.object(sys, "argv", ["spk", str(archive), *args]), redirect_stdout(io.StringIO()), redirect_stderr(stderr):
                if error:
                    with self.assertRaises(SystemExit) as raised:
                        spk.main()
                    self.assertEqual(raised.exception.code, 2)
                    self.assertIn(error, stderr.getvalue().split("error: ")[-1])
                    self.assertFalse(output.exists())
                    self.assertFalse(output.with_suffix(".spk.sha256").exists())
                    return
                spk.main()

            with tarfile.open(output) as outer:
                payload = outer.extractfile("package.tgz").read()
            with tarfile.open(fileobj=io.BytesIO(payload), mode="r:gz") as inner:
                project = yaml.safe_load(inner.extractfile("serviceradar/compose.yaml"))
                collectors = {
                    item.name.split("/")[-1]: inner.extractfile(item).read()
                    for item in inner if item.name.endswith((".docker.toml", ".docker.json"))
                }
            return project["services"], collectors

    def release_with_settings(self, web, gateway):
        source = dict(original)
        path = "serviceradar/docker-compose.yml"
        project = yaml.safe_load(source[path])
        for service, settings, overrides in (
            ("web-ng", {RELEASE_KEY}, web),
            ("agent-gateway", {item.partition("=")[0] for item in GATEWAY_SETTINGS}, gateway),
        ):
            env = project["services"][service]["environment"]
            env[:] = [v for v in env if v.partition("=")[0] not in settings] + overrides
        source[path] = yaml.safe_dump(project).encode()
        return gzip.compress(spk.pack(source))

    def test_local_and_remote_packages_can_verify_and_deliver_agent_releases(self):
        key = f"{RELEASE_KEY}={public_key}"
        for args, web, gateway in (
            ([], [], []),
            (["--lan-ip", LAN, "--agent-host", "monitor.example.com"], [], []),
            ([], [key], []),
            ([], [key], GATEWAY_SETTINGS),
        ):
            with self.subTest(args=args, key=bool(web), mtls=bool(gateway)):
                services, _ = self.build(*args, source=self.release_with_settings(web, gateway))
                for service, required in (("web-ng", [key]), ("agent-gateway", GATEWAY_SETTINGS)):
                    env = services[service]["environment"]
                    for entry in required:
                        name = entry.partition("=")[0]
                        self.assertEqual([v for v in env if v.partition("=")[0] == name], [entry])
                self.assertIn("/var/packages/ServiceRadar/var/data/cert-data:/etc/serviceradar/certs:ro",
                              services["agent-gateway"]["volumes"])

    def test_conflicting_release_settings_leave_no_package(self):
        for web, gateway, error in (
            ([f"{RELEASE_KEY}=untrusted"], [], RELEASE_KEY),
            ([], ["DATASVC_SEC_MODE=plaintext"], "DATASVC_SEC_MODE"),
            ([], ["DATASVC_CERT_NAME=core", "DATASVC_CERT_NAME=gateway"], "DATASVC_CERT_NAME"),
        ):
            with self.subTest(error=error):
                self.build(source=self.release_with_settings(web, gateway), error=error)

    def test_gateway_requires_read_only_client_certificates(self):
        source = dict(original)
        path = "serviceradar/docker-compose.yml"
        project = yaml.safe_load(source[path])
        project["services"]["agent-gateway"]["volumes"].remove("cert-data:/etc/serviceradar/certs:ro")
        source[path] = yaml.safe_dump(project).encode()
        self.build(source=gzip.compress(spk.pack(source)), error="gateway certificates")

    def test_native_agent_owns_local_gateway_and_release_delivery(self):
        loopback = ["127.0.0.1:50052:50052", "127.0.0.1:50053:50053"]
        for args, additional, advertised in (
            ([], {}, "127.0.0.1"),
            (["--lan-ip", LAN, "--otlp-port", "14317"], {"log-collector": OTLP}, "127.0.0.1"),
            (["--lan-ip", LAN, "--agent-host", "monitor.example.com"], {}, "monitor.example.com"),
        ):
            with self.subTest(args=args):
                services, _ = self.build("--native-agent", *args)
                self.assertNotIn("agent", services)
                self.assertFalse(any("agent" in s.get("depends_on", {}) for s in services.values()))
                bindings = {name: s["ports"] for name, s in services.items() if "ports" in s}
                gateway = ([f"{LAN}:50052:50052"] if "--agent-host" in args else []) + loopback
                self.assertEqual(bindings, LOCAL | additional | {"agent-gateway": gateway})
                web = services["web-ng"]
                env = web["environment"]
                for name, value in (
                    ("SERVICERADAR_GATEWAY_ADDR", advertised + ":50052"),
                    ("SERVICERADAR_GATEWAY_SERVER_NAME", "agent-gateway.serviceradar"),
                    (RELEASE_KEY, public_key),
                ):
                    self.assertEqual([v for v in env if v.partition("=")[0] == name], [f"{name}={value}"])
                mount = "/var/packages/ServiceRadar/var/data/onboarding-signing:/etc/serviceradar/onboarding-signing"
                self.assertIn(mount + ":ro", web["volumes"])
                self.assertIn(mount, services["config-updater"]["volumes"])

    def test_native_agent_rejects_incompatible_archives(self):
        path = "serviceradar/docker-compose.yml"
        for failure, expected in (
            ("unsigned", "enrollment signing"),
            ("port", "GATEWAY_ARTIFACT_PORT"),
            ("dependency", "depends on agent"),
        ):
            with self.subTest(failure=failure):
                source = dict(original)
                project = yaml.safe_load(source[path])
                services = project["services"]
                if failure == "unsigned":
                    services["web-ng"]["environment"].append("SERVICERADAR_ONBOARDING_TOKEN_PRIVATE_KEY=")
                elif failure == "port":
                    services["agent-gateway"]["environment"].append("GATEWAY_ARTIFACT_PORT=51000")
                else:
                    services["web-ng"]["depends_on"]["agent"] = {"condition": "service_started"}
                source[path] = yaml.safe_dump(project).encode()
                self.build("--native-agent", source=gzip.compress(spk.pack(source)), error=expected)

    def _snapshot(self, root):
        entries = {}
        for current, dirs, files in os.walk(root, followlinks=False):
            dirs.sort()
            rel_dir = Path(current).relative_to(root).as_posix()
            entries[rel_dir] = ("dir", None)
            for name in sorted(dirs):
                item = Path(current) / name
                if item.is_symlink():
                    entries[item.relative_to(root).as_posix()] = ("symlink", os.readlink(item))
            for name in sorted(files):
                item = Path(current) / name
                rel = item.relative_to(root).as_posix()
                if item.is_symlink():
                    entries[rel] = ("symlink", os.readlink(item))
                else:
                    entries[rel] = ("file", item.read_bytes())
        return entries

    def _package_hooks(self):
        hooks = {}
        for native in (False, True):
            payload = spk.package(release, version, 1, native_agent=native)
            with tarfile.open(fileobj=io.BytesIO(payload)) as outer:
                hooks[native] = {name: outer.extractfile("scripts/" + name).read()
                                 for name in ("preinst", "postinst", "preupgrade")}
        return hooks

    def test_native_agent_flag_rejects_abbreviations(self):
        for flag in ("--n", "--native", "--native-a"):
            with self.subTest(flag=flag):
                self.build(flag, error="unrecognized arguments")

    def test_agent_mode_is_preserved_across_reinstall_and_upgrade(self):
        hooks = self._package_hooks()

        for native in (False, True):
            expected_mode = "native" if native else "bundled"
            with self.subTest(native=native), tempfile.TemporaryDirectory() as tmp:
                data = Path(tmp) / "data"
                install_env = {"SYNOPKG_PKGVAR": tmp, "SYNOPKG_PKG_STATUS": "INSTALL",
                               "wizard_sr_password": "Synthetic-install", "wizard_sr_confirm": "Synthetic-install"}
                for step in ("preinst", "postinst"):
                    subprocess.run(["sh"], input=hooks[native][step], env=install_env, check=True, capture_output=True)
                marker = data / ".agent-mode"
                self.assertTrue(marker.is_file() and not marker.is_symlink())
                self.assertEqual(marker.stat().st_mode & 0o777, 0o600)
                self.assertEqual(marker.read_bytes(), (expected_mode + "\n").encode())
                for name in ("agent-checkers", "agent-data"):
                    self.assertEqual((data / name).is_dir(), not native)
                self.assertTrue((data / "onboarding-signing").is_dir())
                (data / "sentinel").write_bytes(b"retained-state")

                upgrade_env = {"SYNOPKG_PKGVAR": tmp, "SYNOPKG_PKG_STATUS": "UPGRADE"}
                for step, env in (
                    ("preinst", install_env),
                    ("postinst", install_env),
                    ("preupgrade", upgrade_env),
                    ("preinst", upgrade_env),
                    ("postinst", upgrade_env),
                ):
                    subprocess.run(["sh"], input=hooks[native][step], env=env, check=True, capture_output=True)

                before = self._snapshot(Path(tmp))
                for step, env in (
                    ("preupgrade", upgrade_env),
                    ("preinst", install_env),
                    ("preinst", upgrade_env),
                    ("postinst", install_env),
                    ("postinst", upgrade_env),
                ):
                    conflict = subprocess.run(["sh"], input=hooks[not native][step], env=env, capture_output=True)
                    self.assertNotEqual(conflict.returncode, 0, (step, env["SYNOPKG_PKG_STATUS"]))
                    self.assertIn(b"agent mode", conflict.stderr)
                    self.assertEqual(self._snapshot(Path(tmp)), before)

        with tempfile.TemporaryDirectory() as tmp:
            upgrade_env = {"SYNOPKG_PKGVAR": tmp, "SYNOPKG_PKG_STATUS": "UPGRADE"}
            for native in (False, True):
                missing = subprocess.run(["sh"], input=hooks[native]["preinst"], env=upgrade_env, capture_output=True)
                self.assertNotEqual(missing.returncode, 0)
                self.assertIn(b"named-volume", missing.stderr)

    def test_legacy_bundled_storage_and_incomplete_trees_are_enforced_without_mutation(self):
        hooks = self._package_hooks()

        with tempfile.TemporaryDirectory() as tmp:
            data = Path(tmp) / "data"
            for name in ("bootstrap", "agent-data", "agent-checkers"):
                (data / name).mkdir(parents=True)
            (data / "sentinel").write_bytes(b"legacy-bundled")
            install_env = {"SYNOPKG_PKGVAR": tmp, "SYNOPKG_PKG_STATUS": "INSTALL",
                           "wizard_sr_password": "Synthetic-install", "wizard_sr_confirm": "Synthetic-install"}
            upgrade_env = {"SYNOPKG_PKGVAR": tmp, "SYNOPKG_PKG_STATUS": "UPGRADE"}

            before = self._snapshot(Path(tmp))
            for step, env in (
                ("preupgrade", upgrade_env),
                ("preinst", install_env),
                ("preinst", upgrade_env),
                ("postinst", install_env),
                ("postinst", upgrade_env),
            ):
                rejected = subprocess.run(["sh"], input=hooks[True][step], env=env, capture_output=True)
                self.assertNotEqual(rejected.returncode, 0, step)
                self.assertIn(b"agent mode", rejected.stderr)
                self.assertEqual(self._snapshot(Path(tmp)), before)

            for step, env in (
                ("preupgrade", upgrade_env),
                ("preinst", upgrade_env),
                ("postinst", upgrade_env),
                ("preinst", install_env),
            ):
                subprocess.run(["sh"], input=hooks[False][step], env=env, check=True, capture_output=True)
            self.assertEqual(self._snapshot(Path(tmp)), before)

            subprocess.run(["sh"], input=hooks[False]["postinst"], env=install_env, check=True, capture_output=True)
            marker = data / ".agent-mode"
            self.assertEqual(marker.read_bytes(), b"bundled\n")
            self.assertEqual(marker.stat().st_mode & 0o777, 0o600)

        def mkdirs(base, *names):
            for name in names:
                (base / name).mkdir(parents=True, exist_ok=True)

        def setup_case(root, case):
            data = root / "data"
            if case == "data-file":
                data.write_bytes(b"not-a-dir")
                return
            if case == "data-symlink":
                target = root / "external"
                mkdirs(target, "bootstrap", "agent-data", "agent-checkers")
                data.symlink_to(target)
                return
            if case == "data-dangling-symlink":
                data.symlink_to(root / "missing")
                return
            data.mkdir()
            (data / "sentinel").write_bytes(b"keep")
            if case == "empty":
                return
            layouts = {
                "unmarked-native-layout": (None, ("bootstrap", "onboarding-signing")),
                "legacy-missing-agent-checkers": (None, ("bootstrap", "agent-data")),
                "legacy-missing-agent-data": (None, ("bootstrap", "agent-checkers")),
                "legacy-missing-bootstrap": (None, ("agent-data", "agent-checkers")),
                "native-missing-signing": (b"native\n", ("bootstrap",)),
                "native-missing-bootstrap": (b"native\n", ("onboarding-signing",)),
                "native-with-agent-dir": (b"native\n", ("bootstrap", "onboarding-signing", "agent-data")),
                "bundled-missing-agent-data": (b"bundled\n", ("bootstrap", "agent-checkers")),
                "bundled-missing-both-agent-dirs": (b"bundled\n", ("bootstrap", "onboarding-signing")),
                "bundled-missing-bootstrap": (b"bundled\n", ("agent-data", "agent-checkers")),
            }
            if case in layouts:
                marker_bytes, dirs = layouts[case]
                if marker_bytes is not None:
                    (data / ".agent-mode").write_bytes(marker_bytes)
                mkdirs(data, *dirs)
            elif case == "native-with-agent-symlink":
                (data / ".agent-mode").write_bytes(b"native\n")
                mkdirs(data, "bootstrap", "onboarding-signing")
                (data / "agent-checkers").symlink_to(root / "missing")
            elif case == "native-signing-symlink":
                (data / ".agent-mode").write_bytes(b"native\n")
                mkdirs(data, "bootstrap")
                mkdirs(root, "ext-signing")
                (data / "onboarding-signing").symlink_to(root / "ext-signing")
            elif case == "bundled-agent-symlink":
                (data / ".agent-mode").write_bytes(b"bundled\n")
                mkdirs(data, "bootstrap", "agent-data")
                mkdirs(root, "ext-checkers")
                (data / "agent-checkers").symlink_to(root / "ext-checkers")
            elif case == "bootstrap-symlink":
                (data / ".agent-mode").write_bytes(b"bundled\n")
                mkdirs(root, "ext-bootstrap")
                (data / "bootstrap").symlink_to(root / "ext-bootstrap")
                mkdirs(data, "agent-data", "agent-checkers")
            elif case == "marker-symlink":
                target = root / "ext-mode"
                target.write_bytes(b"bundled\n")
                (data / ".agent-mode").symlink_to(target)
                mkdirs(data, "bootstrap", "agent-data", "agent-checkers")
            elif case == "marker-dir":
                mkdirs(data, ".agent-mode", "bootstrap", "agent-data", "agent-checkers")
            else:
                mkdirs(data, "bootstrap", "onboarding-signing", "agent-data", "agent-checkers")
                malformed = {
                    "marker-empty": b"",
                    "marker-no-newline": b"native",
                    "marker-extra-newline": b"native\n\n",
                    "marker-extra-line": b"bundled\nextra\n",
                    "marker-padded": b" native\n",
                    "marker-unknown": b"custom\n",
                    "marker-nul": b"native\x00\n",
                }
                (data / ".agent-mode").write_bytes(malformed[case])

        cases = (
            "data-file", "data-symlink", "data-dangling-symlink", "empty",
            "unmarked-native-layout", "legacy-missing-agent-checkers",
            "legacy-missing-agent-data", "legacy-missing-bootstrap",
            "native-missing-signing", "native-missing-bootstrap",
            "native-with-agent-dir", "native-with-agent-symlink",
            "native-signing-symlink", "bundled-missing-agent-data",
            "bundled-missing-both-agent-dirs", "bundled-missing-bootstrap",
            "bundled-agent-symlink", "bootstrap-symlink",
            "marker-symlink", "marker-dir", "marker-empty",
            "marker-no-newline", "marker-extra-newline", "marker-extra-line",
            "marker-padded", "marker-unknown", "marker-nul",
        )
        for case in cases:
            with self.subTest(case=case), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                setup_case(root, case)
                before = self._snapshot(root)
                install_env = {"SYNOPKG_PKGVAR": tmp, "SYNOPKG_PKG_STATUS": "INSTALL",
                               "wizard_sr_password": "Synthetic-install", "wizard_sr_confirm": "Synthetic-install"}
                upgrade_env = {"SYNOPKG_PKGVAR": tmp, "SYNOPKG_PKG_STATUS": "UPGRADE"}
                for native in (False, True):
                    for step, env in (
                        ("preupgrade", upgrade_env),
                        ("preinst", install_env),
                        ("preinst", upgrade_env),
                        ("postinst", install_env),
                        ("postinst", upgrade_env),
                    ):
                        result = subprocess.run(["sh"], input=hooks[native][step], env=env, capture_output=True)
                        self.assertNotEqual(result.returncode, 0, (case, native, step, env["SYNOPKG_PKG_STATUS"]))
                        self.assertEqual(self._snapshot(root), before, (case, native, step))

    def test_only_requested_endpoints_are_published(self):
        for args, expected in [
            ([], {}),
            (["--syslog-port", "5514"], {"log-collector": SYSLOG}),
            (["--otlp-port", "14317"], {"log-collector": OTLP}),
            (["--trap-port", "1162"], {"trapd": TRAPS}),
            (["--syslog-port", "5514", "--trap-port", "1162", "--otlp-port", "14317",
              "--agent-host", "monitor.example.com"],
             {"log-collector": SYSLOG + OTLP, "trapd": TRAPS, "agent-gateway": [f"{LAN}:50052:50052"]}),
            (["--otlp-port", "65535", "--trap-port", "65535"],
             {"log-collector": [f"{LAN}:65535:4317/tcp"], "trapd": [f"{LAN}:65535:1162/udp"]}),
            (["--agent-host", "monitor.example.com", "--trap-port", "443"],
             {"trapd": [f"{LAN}:443:1162/udp"], "agent-gateway": [f"{LAN}:50052:50052"]}),
        ]:
            with self.subTest(args=args):
                services, files = self.build(*(["--lan-ip", LAN, *args] if args else []))
                self.assertIn("agent", services)
                ports = {name: s["ports"] for name, s in services.items() if "ports" in s}
                self.assertEqual(ports, LOCAL | expected)
                self.assertEqual("trapd" in services, "trapd" in expected)
                self.assertNotIn("flow-collector", services)
                self.assertNotIn("starrocks", services)
                gateway = any(v.startswith("PHX_HOST=monitor.example.com") for v in services["web-ng"]["environment"])
                self.assertEqual(gateway, "agent-gateway" in expected)
                if "--syslog-port" in args:
                    config = tomllib.loads(files["flowgger.docker.toml"].decode())
                    udp, tcp = config["input"], config["inputs"][0]
                    self.assertEqual((udp["type"], udp["listen"]), ("udp", "0.0.0.0:1514"))
                    self.assertEqual((tcp["type"], tcp["listen"]), ("tcp", "0.0.0.0:1514"))
                if "--otlp-port" in args:
                    self.assertEqual(files["otel.docker.toml"], original["serviceradar/docker/compose/otel.docker.toml"])

    def test_trap_receiver_has_an_unprivileged_port_and_writable_private_spool(self):
        services, files = self.build("--lan-ip", LAN, "--trap-port", "162")
        trap = services["trapd"]
        self.assertNotIn("profiles", trap)
        self.assertEqual(trap["ports"], [f"{LAN}:162:1162/udp"])
        self.assertNotIn("NET_BIND_SERVICE", trap.get("cap_add", []))
        self.assertEqual(trap["user"], "10001:10001")
        self.assertIn("TRAPD_SPOOL_PERSISTENT=true", trap["environment"])
        self.assertEqual(json.loads(files["trapd.docker.json"])["listen_addr"], "0.0.0.0:1162")
        data = "/var/packages/ServiceRadar/var/data/trapd-data"
        self.assertIn(data + ":/var/lib/serviceradar", trap["volumes"])
        self.assertIn(data + ":/storage/trapd-data", services["storage-init"]["volumes"])
        self.assertEqual(trap["depends_on"]["storage-init"]["condition"], "service_completed_successfully")

    def test_bad_listener_combinations_leave_no_package(self):
        for args, error in [
            (["--otlp-port", "4317"], "--lan-ip"),
            (["--lan-ip", LAN, "--trap-port", "0"], "1..65535"),
            (["--lan-ip", LAN, "--syslog-port", "65536"], "1..65535"),
            (["--lan-ip", LAN, "--otlp-port", "-1"], "1..65535"),
            (["--lan-ip", LAN, "--syslog-port", "5000", "--trap-port", "5000"], "5000/udp"),
            (["--lan-ip", LAN, "--syslog-port", "5001", "--otlp-port", "5001"], "5001/tcp"),
            (["--lan-ip", LAN, "--agent-host", "monitor.example.com", "--syslog-port", "443"], "443/tcp"),
            (["--lan-ip", LAN, "--agent-host", "monitor.example.com", "--otlp-port", "443"], "443/tcp"),
            (["--lan-ip", LAN, "--agent-host", "monitor.example.com", "--syslog-port", "50052"], "50052/tcp"),
            (["--lan-ip", LAN, "--agent-host", "monitor.example.com", "--otlp-port", "50052"], "50052/tcp"),
            (["--native-agent", "--lan-ip", LAN, "--agent-host", "monitor.example.com",
              "--syslog-port", "50052"], "50052/tcp"),
        ]:
            with self.subTest(args=args):
                self.build(*args, error=error)

        for address in ("0.0.0.0", "127.0.0.1", "192.0.2.10", "224.0.0.1", "::1", "nas.example.com"):
            with self.subTest(address=address):
                self.build("--lan-ip", address, "--syslog-port", "514", error="--lan-ip")

    def test_incompatible_collectors_are_rejected(self):
        for name, old, replacement, option, error in [
            ("otel", b"[grpc_tls]", b'[grpc_tls]\nclient_auth = "none"', "--otlp-port", "mTLS"),
            ("otel", b'[grpc_tls]', b'[disabled_tls]', "--otlp-port", "mTLS"),
            ("flowgger", b'type = "tcp"', b'type = "udp"', "--syslog-port", "TCP and UDP"),
            ("log-collector", b"enabled = true", b"enabled = false", "--syslog-port", "flowgger"),
        ]:
            with self.subTest(collector=name, replacement=replacement):
                path = f"serviceradar/docker/compose/{name}.docker.toml"
                source = dict(original)
                source[path] = source[path].replace(old, replacement, 1)
                self.build("--lan-ip", LAN, option, "5514",
                           source=gzip.compress(spk.pack(source)), error=error)

    def test_traps_require_a_receiver_with_persistent_storage(self):
        path = "serviceradar/docker-compose.yml"
        for error in ("does not include trapd", "persistent spool"):
            with self.subTest(error=error):
                source = dict(original)
                project = yaml.safe_load(source[path])
                receiver = project["services"]["trapd"]
                if error == "persistent spool":
                    receiver["environment"].remove("TRAPD_SPOOL_PERSISTENT=true")
                else:
                    del project["services"]["trapd"]
                source[path] = yaml.safe_dump(project).encode()
                self.build("--lan-ip", LAN, "--trap-port", "1162",
                           source=gzip.compress(spk.pack(source)), error=error)


if __name__ == "__main__":
    archive_path, version_path, key_path = sys.argv[1:]
    public_key, = [s for s in Path(key_path).read_text().splitlines() if s and not s.startswith("#")]
    release = Path(archive_path).read_bytes()
    version = Path(version_path).read_text().strip()
    with tarfile.open(fileobj=io.BytesIO(release), mode="r:gz") as archive:
        original = {item.name: archive.extractfile(item).read() if item.isfile() else None for item in archive}
    unittest.main(argv=sys.argv[:1])
