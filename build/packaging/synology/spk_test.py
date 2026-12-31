"""Exercise the DSM archive and Container Manager project contract."""

import gzip
import http.server
import io
import json
import os
from pathlib import Path
import re
import secrets
import struct
import subprocess
import tarfile
import tempfile
import threading
import tomllib
import unittest

import yaml
from python.runfiles import runfiles

from build.packaging.synology import spk


class SynologyPackageTest(unittest.TestCase):
    def setUp(self):
        self.source = self.release()

    def release(self, **web_options):
        return gzip.compress(spk.pack({
            "serviceradar/docker/compose/flowgger.docker.toml": (
                b'[input]\nlisten = "0.0.0.0:514"\n[[inputs]]\nlisten = "0.0.0.0:514"\n'
            ),
            "serviceradar/docker-compose.yml": yaml.safe_dump({
                "volumes": {"admin-creds": None, "agent-checkers": None, "agent-data": None,
                            "cnpg-credentials": None, "nats-creds": None, "cert-data": None},
                "services": {
                    "agent": {"image": "example.invalid/agent:v1.15.1",
                              "volumes": ["agent-data:/var/lib/serviceradar", "agent-checkers:/etc/serviceradar/checkers"]},
                    "core-elx": {
                        "image": "example.invalid/core:v1.15.1",
                        "environment": ["HOST=${PUBLIC_HOST:-${TURN_EXTERNAL_HOSTNAME}}"],
                        "volumes": [
                            "${DEVICE_ENRICHMENT_RULES_DIR_HOST:-./docker/compose/rules/device-enrichment}:"
                            "/var/lib/serviceradar/rules/device-enrichment:ro",
                        ],
                    },
                    "web-ng": {"image": "example.invalid/ui:v1.15.1", **web_options},
                    "config-updater": {
                        "image": "alpine:3.24",
                        "command": "sh /bootstrap-admin.sh",
                        "volumes": ["admin-creds:/etc/serviceradar/admin", "./bootstrap-admin.sh:/bootstrap-admin.sh:ro"],
                    },
                    "telemetry-writer": {
                        "image": "example.invalid/writer:1",
                        "volumes": [{
                            "type": "volume",
                            "source": "cnpg-credentials",
                            "target": "/etc/serviceradar/cnpg",
                            "read_only": True,
                            "volume": {"subpath": "writer"},
                        }],
                    },
                    "agent-gateway": {"image": "example.invalid/gateway:1", "ports": ["50052:50052"],
                                      "volumes": ["cert-data:/etc/serviceradar/certs:ro"]},
                    "caddy": {"image": "example.invalid/web:2", "ports": ["80:80"]},
                    "cnpg-migrator": {"volumes": ["/var/run/docker.sock:/var/run/docker.sock"]},
                    "db-credentials": {"image": "alpine:3.24",
                                       "depends_on": {"cnpg-migrator": {}}},
                    "dgraph": {"image": "example.invalid/graph:3", "cpus": "2.0", "ports": ["8080:8080"]},
                    "optional": {"profiles": ["optional"]},
                },
            }).encode(),
        }))

    def parse_info(self, text):
        info = {}
        for line in text.splitlines():
            match = re.fullmatch(r'([A-Za-z_][A-Za-z0-9_]*)="([^"\\]*)"', line)
            self.assertIsNotNone(match, f"invalid INFO line: {line!r}")
            key, value = match.groups()
            self.assertNotIn(key, info, f"duplicate INFO key: {key}")
            info[key] = value
        return info

    def compose_release(self):
        locator = runfiles.Create()
        return (Path(locator.Rlocation(os.environ["COMPOSE_ARCHIVE"])).read_bytes(),
                Path(locator.Rlocation(os.environ["RELEASE_VERSION"])).read_text().strip())

    def test_agent_access_is_explicit_and_uses_verified_gateway_identity(self):
        def render(source=self.source, version="1.15.1", **settings):
            files = spk.project_files(source, version, **settings)
            return yaml.safe_load(files["serviceradar/compose.yaml"])["services"]

        self.assertNotIn("ports", render()["agent-gateway"])
        host = "monitor.example.com"
        with self.assertRaisesRegex(ValueError, "enrollment signing"):
            render(agent_host=host, lan_ip="192.0.2.10")
        release, version = self.compose_release()
        for name, address, error in [
            (host, None, "provide both --agent-host"),
            (None, "192.0.2.10", "provide both --agent-host"),
            ("https://example.com/", "192.0.2.10", "provide both --agent-host"),
            (host, "0.0.0.0", "private NAS LAN address"),
            (host, "127.0.0.1", "private NAS LAN address"),
        ]:
            with self.subTest(host=name, lan_ip=address), self.assertRaisesRegex(ValueError, error):
                render(release, version, agent_host=name, lan_ip=address)

    def test_private_bind_mounts(self):
        rules = "${DEVICE_ENRICHMENT_RULES_DIR_HOST:-./docker/compose/rules/device-enrichment}"
        source = self.release(volumes=[
            "admin-creds:/admin:ro",
            "${NATS_CREDS_DIR:-nats-creds}:/creds:ro",
            f"{rules}:/var/lib/serviceradar/rules/device-enrichment",
        ])
        project = yaml.safe_load(spk.project_files(source, "1.15.1")["serviceradar/compose.yaml"])
        self.assertNotIn("volumes", project)
        root = "/var/packages/ServiceRadar/var/data/"
        services = project["services"]
        mounts = services["web-ng"]["volumes"]
        self.assertIn(root + "admin-creds:/admin:ro", mounts)
        self.assertIn(root + "nats-creds:/creds:ro", mounts)
        self.assertIn(root + "device-enrichment-rules:/var/lib/serviceradar/rules/device-enrichment", mounts)
        self.assertIn(root + "device-enrichment-rules:/var/lib/serviceradar/rules/device-enrichment:ro",
                      services["core-elx"]["volumes"])
        self.assertIn(root + "cnpg-credentials/writer:/etc/serviceradar/cnpg:ro",
                      services["telemetry-writer"]["volumes"])
        self.assertIn(root + "admin-creds:/etc/serviceradar/admin",
                      services["config-updater"]["volumes"])
        self.assertEqual(services["storage-init"]["volumes"],
                         [root + "device-enrichment-rules:/storage/device-enrichment-rules"])
        self.assertEqual(services["web-ng"]["depends_on"]["storage-init"],
                         {"condition": "service_completed_successfully"})
        self.assertEqual(services["core-elx"]["depends_on"]["storage-init"],
                         {"condition": "service_completed_successfully"})
        for bad in (
            "../outside:/admin",
            "./../outside:/admin",
            "/etc/shadow:/admin:ro",
            "${HOST_SECRET:-/etc/shadow}:/admin:ro",
            "unknown:/admin",
            {"type": "bind", "source": "/etc/shadow", "target": "/admin"},
            {"type": "volume", "source": "cnpg-credentials", "target": "/admin", "volume": {"subpath": "../other"}},
            {"type": "volume", "source": "unknown", "target": "/admin"},
            {"type": "volume", "source": "cnpg-credentials", "target": "/admin", "volume": {"nocopy": True}},
        ):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                spk.project_files(self.release(volumes=[bad]), "1.15.1")

    def test_writer_bind_is_specific_to_read_only_writer_credentials(self):
        mount = {
            "type": "volume", "source": "cnpg-credentials",
            "target": "/etc/serviceradar/cnpg", "read_only": True,
            "volume": {"subpath": "writer"},
        }
        invalid = [
            ("web-ng", mount),
            ("telemetry-writer", {**mount, "read_only": False}),
            ("telemetry-writer", {**mount, "source": "admin-creds"}),
            ("telemetry-writer", {**mount, "volume": {}}),
            ("telemetry-writer", {**mount, "volume": {"subpath": "writer/other"}}),
            ("telemetry-writer", {**mount, "target": "/other"}),
        ]
        for service, item in invalid:
            project = {
                "volumes": {"cnpg-credentials": {}, "admin-creds": {}},
                "services": {service: {"volumes": [item]}},
            }
            with self.subTest(service=service, mount=item), self.assertRaises(ValueError):
                spk.bind_storage(project)

    def test_packages_verified_compose_release_archive(self):
        archive_bytes, version = self.compose_release()
        root = "/var/packages/ServiceRadar/var/data/"
        for revision, kwargs in ((1, {}), (2, {"agent_host": "monitor.example.com", "lan_ip": "192.0.2.10"})):
            with self.subTest(revision=revision, kwargs=kwargs):
                outer_bytes = spk.package(archive_bytes, version, revision, **kwargs)
                with tarfile.open(fileobj=io.BytesIO(outer_bytes), mode="r:") as outer:
                    postinst = outer.extractfile("scripts/postinst").read()
                    payload = outer.extractfile("package.tgz").read()
                with tarfile.open(fileobj=io.BytesIO(payload), mode="r:gz") as inner:
                    project = yaml.safe_load(inner.extractfile("serviceradar/compose.yaml"))
                self.assertNotIn("volumes", project)
                services = project["services"]
                self.assertNotIn("cnpg-migrator", services)
                for name, service in services.items():
                    for mount in service.get("volumes", []):
                        self.assertIsInstance(mount, str, name)
                        source = mount.split(":", 1)[0]
                        self.assertTrue(source.startswith(("./", root)), f"{name}: {mount}")
                        self.assertNotIn("docker.sock", source, name)
                self.assertIn(root + "cnpg-credentials/writer:/etc/serviceradar/cnpg:ro",
                              services["telemetry-writer"]["volumes"])
                self.assertNotIn(root + "cnpg-credentials:/etc/serviceradar/cnpg:ro",
                                 services["telemetry-writer"]["volumes"])
                self.assertIn(root + "device-enrichment-rules:/var/lib/serviceradar/rules/device-enrichment",
                              services["web-ng"]["volumes"])
                self.assertIn(root + "device-enrichment-rules:/var/lib/serviceradar/rules/device-enrichment:ro",
                              services["core-elx"]["volumes"])
                self.assertEqual(services["storage-init"]["volumes"], [
                    root + "datasvc-data:/storage/datasvc-data",
                    root + "device-enrichment-rules:/storage/device-enrichment-rules",
                    root + "log-collector-data:/storage/log-collector-data",
                    root + "logs:/storage/logs",
                ])
                for name in ("datasvc", "log-collector", "web-ng", "core-elx"):
                    self.assertEqual(services[name]["depends_on"]["storage-init"],
                                     {"condition": "service_completed_successfully"})
                published = {name: svc["ports"] for name, svc in services.items() if "ports" in svc}
                expected_ports = {"caddy": ["127.0.0.1:18080:80"]}
                if kwargs:
                    expected_ports["agent-gateway"] = ["192.0.2.10:50052:50052"]
                    env = services["web-ng"]["environment"]
                    self.assertIn("PHX_HOST=monitor.example.com", env)
                    self.assertEqual([v for v in env if v.startswith("PHX_CHECK_ORIGIN=")], [
                        "PHX_CHECK_ORIGIN=https://monitor.example.com,http://localhost:18080,http://127.0.0.1:18080"
                    ])
                    self.assertIn("SERVICERADAR_GATEWAY_ADDR=monitor.example.com:50052", env)
                    self.assertIn("SERVICERADAR_GATEWAY_SERVER_NAME=agent-gateway.serviceradar", env)
                self.assertEqual(published, expected_ports)
                with tempfile.TemporaryDirectory() as tmp:
                    password = secrets.token_hex(12)
                    env = {
                        "SYNOPKG_PKG_STATUS": "INSTALL",
                        "SYNOPKG_PKGVAR": tmp,
                        "wizard_sr_password": password,
                        "wizard_sr_confirm": password,
                    }
                    subprocess.run(["sh"], input=postinst, env=env, check=True, capture_output=True)
                    for path in (
                        "data/cnpg-credentials",
                        "data/cnpg-credentials/writer",
                        "data/device-enrichment-rules",
                        "data/datasvc-data",
                        "data/log-collector-data",
                        "data/logs",
                        "data/bootstrap",
                    ):
                        self.assertTrue((Path(tmp) / path).is_dir(), path)

    def test_uninstall_only_stages_private_data_on_confirmed_removal(self):
        with tarfile.open(fileobj=io.BytesIO(spk.package(self.source, "1.15.1", 1))) as archive:
            step, = json.load(archive.extractfile("WIZARD_UIFILES/uninstall_uifile"))
            keep, delete = step["items"][0]["subitems"]
            self.assertIs(keep["defaultValue"], True)
            self.assertIs(delete["defaultValue"], False)
            hook = archive.extractfile("scripts/preuninst").read()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            var, scratch = root / "var", root / "scratch"
            data = var / "data"
            data.mkdir(parents=True)
            scratch.mkdir()
            (data / "record").write_text("synthetic")
            (var / "other").touch()

            def run(status, choice, retain=None):
                env = {"SYNOPKG_PKG_STATUS": status, "SYNOPKG_PKGVAR": str(var),
                       "SYNOPKG_PKGTMP": str(scratch)}
                if choice is not None:
                    env[delete["key"]] = choice
                if retain is not None:
                    env[keep["key"]] = retain
                return subprocess.run(["sh"], input=hook, env=env, capture_output=True)

            for status, choice, retain in (
                ("UPGRADE", "true", "false"),
                ("UNINSTALL", None, None),
                ("UNINSTALL", None, "false"),
                ("UNINSTALL", "", "false"),
                ("UNINSTALL", "true", None),
                ("UNINSTALL", "true", ""),
                ("UNINSTALL", "true", "no"),
                ("UNINSTALL", "false", "true"),
                ("UNINSTALL", "yes", "false"),
                ("UNINSTALL", "true", "true"),
            ):
                with self.subTest(status=status, choice=choice, retain=retain):
                    self.assertEqual(run(status, choice, retain).returncode, 0)
                    self.assertTrue((data / "record").exists())
            scratch.rmdir()
            self.assertNotEqual(run("UNINSTALL", "true", "false").returncode, 0)
            scratch.mkdir()
            data.rename(var / "saved")
            data.symlink_to(var / "saved")
            self.assertNotEqual(run("UNINSTALL", "true", "false").returncode, 0)
            data.unlink()
            (var / "saved").rename(data)
            self.assertEqual(run("UNINSTALL", "true", "false").returncode, 0)
            self.assertFalse(data.exists())
            self.assertTrue((var / "other").exists())
            self.assertEqual((scratch / "serviceradar-delete/record").read_text(), "synthetic")

    def test_dsm_package_center_icons(self):
        data = spk.package(self.source, "1.15.1", 1)
        with tarfile.open(fileobj=io.BytesIO(data), mode="r:") as archive:
            for name, size in (("PACKAGE_ICON.PNG", 64), ("PACKAGE_ICON_256.PNG", 256)):
                with self.subTest(name=name):
                    header = archive.extractfile(name).read(24)
                    self.assertEqual(header[:16], b"\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR")
                    self.assertEqual(struct.unpack(">II", header[16:]), (size, size))

    def test_container_manager_owns_one_socket_free_project(self):
        data = spk.package(self.source, "1.15.1", 1)
        with tarfile.open(fileobj=io.BytesIO(data), mode="r:") as archive:
            info = self.parse_info(archive.extractfile("INFO").read().decode())
            self.assertEqual(info["install_dep_packages"], "ContainerManager>=20.10.23-1432")
            self.assertEqual(info["version"], "1.15.1-0001")
            self.assertTrue(archive.getmember("scripts/start-stop-status").mode & 0o100)
            privilege = json.load(archive.extractfile("conf/privilege"))
            self.assertEqual(privilege["defaults"]["run-as"], "package")
            resources = json.load(archive.extractfile("conf/resource"))
            project, = resources["docker-project"]["projects"]
            self.assertFalse(project["build_params"]["build"])
            payload = archive.extractfile("package.tgz").read()
        with tarfile.open(fileobj=io.BytesIO(payload), mode="r:gz") as package:
            compose = yaml.safe_load(package.extractfile(project["path"] + "/compose.yaml"))
            path = project["path"] + "/docker/compose/flowgger.docker.toml"
            mount, = compose["services"]["web-ng"]["volumes"]
            source, target, mode = mount.split(":")
            self.assertEqual(mode, "ro")
            self.assertEqual(target, "/app/lib/mdex_native-0.3.6/priv/native/"
                             "libmdex_native_nif-v0.3.6-nif-2.15-x86_64-unknown-linux-gnu.so")
            library = package.extractfile("serviceradar/" + source.removeprefix("./"))
            self.assertEqual(library.read(4), b"\x7fELF")
            self.assertIn("serviceradar/MDEx-LICENSE.txt", package.getnames())
            listeners = tomllib.load(package.extractfile(path))
            for entry in [listeners["input"], *listeners["inputs"]]:
                self.assertEqual(entry["listen"], "0.0.0.0:1514")
        services = compose["services"]
        self.assertEqual(set(services), {
            "agent", "caddy", "agent-gateway", "config-updater", "web-ng", "core-elx",
            "db-credentials", "dgraph", "telemetry-writer",
        })
        self.assertNotIn("depends_on", services["db-credentials"])
        self.assertEqual(services["db-credentials"]["user"], "0:0")
        self.assertEqual(services["core-elx"]["user"], "10001:10001")
        self.assertEqual(services["core-elx"]["environment"],
                         ["HOST=${PUBLIC_HOST:-${TURN_EXTERNAL_HOSTNAME:-}}"])
        self.assertNotIn("ports", services["dgraph"])
        self.assertNotIn("cpus", services["dgraph"])
        self.assertEqual(services["caddy"]["ports"], ["127.0.0.1:18080:80"])

    def test_wizard_bootstraps_once_without_disclosing_password(self):
        with tarfile.open(fileobj=io.BytesIO(spk.package(self.source, "1.15.1", 8))) as outer:
            wizard, = json.load(outer.extractfile("WIZARD_UIFILES/install_uifile"))
            fields = [field for item in wizard["items"] if item.get("type") == "password"
                      for field in item["subitems"]]
            self.assertEqual(len(fields), 2)
            password, confirm = [field["key"] for field in fields]
            self.assertNotEqual(password, confirm)
            hooks = [outer.extractfile("scripts/" + step).read() for step in ("preinst", "postinst")]
            payload = outer.extractfile("package.tgz").read()
        secret = "Example $()'&! 123"
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            env = {"SYNOPKG_PKG_STATUS": "INSTALL", "SYNOPKG_PKGVAR": tmp}
            for hook in hooks:
                for bad in ("", "short", "x" * 73, " leading space", "trailing space ", "two\nlines now"):
                    result = subprocess.run(["sh"], input=hook, capture_output=True,
                                            env={**env, password: bad, confirm: bad})
                    self.assertNotEqual(result.returncode, 0)
                result = subprocess.run(["sh"], input=hook, capture_output=True,
                                        env={**env, password: secret, confirm: "different value"})
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn(secret.encode(), result.stdout + result.stderr)
                result = subprocess.run(["sh"], input=hook, capture_output=True, check=True,
                                        env={**env, password: secret, confirm: secret})
                self.assertNotIn(secret.encode(), result.stdout + result.stderr)

            self.assertTrue((root / "data/admin-creds").is_dir())
            self.assertEqual((root / "data").stat().st_mode & 0o777, 0o700)
            staged = root / "data/bootstrap/admin-password"
            self.assertEqual(staged.stat().st_mode & 0o777, 0o600)
            self.assertEqual(staged.read_text(), secret)
            with tarfile.open(fileobj=io.BytesIO(payload)) as inner:
                project = yaml.safe_load(inner.extractfile("serviceradar/compose.yaml"))
                worker = project["services"]["config-updater"]
                self.assertIn("/var/packages/ServiceRadar/var/data/bootstrap:/bootstrap", worker["volumes"])
                source, target, mode = next(v.split(":") for v in worker["volumes"]
                                            if v.endswith(":/dsm-bootstrap.sh:ro"))
                script = inner.extractfile("serviceradar/" + source.removeprefix("./")).read()
                self.assertEqual(worker["command"], ["sh", target])
                self.assertEqual(worker["working_dir"], "/")
            (root / "bootstrap").symlink_to(root / "data/bootstrap")
            admin = root / "etc/serviceradar/admin"
            admin.mkdir(parents=True)
            destination = admin / "admin-password"
            # Simulate an upstream bootstrap which prints the password on both streams.
            (root / "bootstrap-admin.sh").write_text(
                "cat etc/serviceradar/admin/admin-password\n"
                "cat etc/serviceradar/admin/admin-password >&2\ntouch initialized\n"
            )
            result = subprocess.run(["sh"], cwd=root, input=script, capture_output=True, check=True)
            self.assertTrue((root / "initialized").exists())
            self.assertNotIn(secret.encode(), result.stdout + result.stderr)
            self.assertEqual(destination.read_text(), secret)
            self.assertEqual(destination.stat().st_mode & 0o777, 0o600)
            self.assertFalse(staged.exists())
            destination.write_text("Changed after first login")
            for hook in hooks:
                subprocess.run(["sh"], input=hook, check=True, env={**env, "SYNOPKG_PKG_STATUS": "UPGRADE"})
            subprocess.run(["sh"], cwd=root, input=script, check=True, capture_output=True)
            self.assertEqual(destination.read_text(), "Changed after first login")
            destination.unlink()
            (root / "initialized").unlink()
            self.assertNotEqual(subprocess.run(["sh"], cwd=root, input=script, capture_output=True).returncode, 0)
            self.assertFalse((root / "initialized").exists())

    def test_status_script_checks_health_ready(self):
        data = spk.package(self.source, "1.15.1", 1)
        with tarfile.open(fileobj=io.BytesIO(data), mode="r:") as archive:
            member = archive.getmember("scripts/start-stop-status")
            content = archive.extractfile(member).read()

        ready_status = [503]
        paths = []

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                paths.append(self.path)
                if self.path == "/health/ready":
                    body = b"ready" if ready_status[0] == 200 else b"not ready"
                    self.send_response(ready_status[0])
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                else:
                    self.send_response(302)
                    self.send_header("Location", "/users/log-in")
                    self.send_header("Content-Length", "0")
                    self.end_headers()

            def log_message(self, format, *args):
                pass

        class ReusableHTTPServer(http.server.ThreadingHTTPServer):
            allow_reuse_address = True
            daemon_threads = True

        with tempfile.TemporaryDirectory() as tmpdir:
            script = Path(tmpdir) / "start-stop-status"
            script.write_bytes(content)
            script.chmod(member.mode & 0o777)

            for verb in ("start", "stop", "prestart", "prestop"):
                result = subprocess.run([str(script), verb], check=False)
                self.assertEqual(result.returncode, 0, verb)
            invalid = subprocess.run([str(script), "invalid"], check=False)
            self.assertEqual(invalid.returncode, 1)

            with ReusableHTTPServer(("127.0.0.1", 18080), Handler) as server:
                thread = threading.Thread(target=server.serve_forever, daemon=True)
                thread.start()
                try:
                    unready = subprocess.run([str(script), "status"], check=False)
                    self.assertEqual(unready.returncode, 3)
                    self.assertEqual(paths, ["/health/ready"])

                    paths.clear()
                    ready_status[0] = 200
                    ready = subprocess.run([str(script), "status"], check=False)
                    self.assertEqual(ready.returncode, 0)
                    self.assertEqual(paths, ["/health/ready"])
                finally:
                    server.shutdown()
                    thread.join(timeout=5)

            stopped = subprocess.run([str(script), "status"], check=False)
            self.assertEqual(stopped.returncode, 3)

    def test_portable_library_only_for_affected_releases(self):
        for version, needed in [("1.16.1", True), ("1.16.2", True), ("1.16.3", False), ("2.33.4", False)]:
            with self.subTest(version=version):
                source = gzip.compress(gzip.decompress(self.source).replace(b"1.15.1", version.encode()))
                files = spk.project_files(source, version)
                self.assertEqual("serviceradar/mdex.so" in files, needed)
                self.assertEqual("serviceradar/MDEx-LICENSE.txt" in files, needed)
                web = yaml.safe_load(files["serviceradar/compose.yaml"])["services"]["web-ng"]
                self.assertEqual(any(v.startswith("./mdex.so:") for v in web.get("volumes", [])), needed)

    def test_mislabeled_release_fails(self):
        with self.assertRaisesRegex(ValueError, "version"):
            spk.package(self.source, "2.4.0", 1)

    def test_rejects_different_web_image_before_applying_mdex(self):
        source = self.release(image="example.invalid/ui:v1.15.2")
        with self.assertRaisesRegex(ValueError, "web image"):
            spk.package(source, "1.15.1", 1)

    def test_rejects_docker_socket_in_retained_service(self):
        for mount in [
            "/var/run/docker.sock:/run/engine",
            {"type": "bind", "source": "/var/run/docker.sock", "target": "/run/engine"},
        ]:
            with self.subTest(mount=mount), self.assertRaisesRegex(ValueError, "Docker socket"):
                spk.package(self.release(volumes=[mount]), "1.15.1", 1)


if __name__ == "__main__":
    unittest.main()
