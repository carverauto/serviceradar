"""Exercise the DSM archive and Container Manager project contract."""

import gzip
import http.server
import io
import json
from pathlib import Path
import subprocess
import tarfile
import tempfile
import threading
import tomllib
import unittest

import yaml

from build.packaging.synology import spk


class SynologyPackageTest(unittest.TestCase):
    def setUp(self):
        self.source = self.release()

    def release(self, **web_options):
        return gzip.compress(spk.pack({
            "serviceradar/docker/compose/flowgger.docker.toml": (
                b'[input]\nlisten = "0.0.0.0:514"\n[[inputs]]\nlisten = "0.0.0.0:514"\n'
            ),
            "serviceradar/docker-compose.yml": yaml.safe_dump({"services": {
                "core-elx": {
                    "image": "example.invalid/core:v1.15.1",
                    "environment": ["HOST=${PUBLIC_HOST:-${TURN_EXTERNAL_HOSTNAME}}"],
                },
                "web-ng": {"image": "example.invalid/ui:v1.15.1", **web_options},
                "caddy": {"image": "example.invalid/web:2", "ports": ["80:80"]},
                "cnpg-migrator": {"volumes": ["/var/run/docker.sock:/var/run/docker.sock"]},
                "db-credentials": {"image": "alpine:3.24",
                                   "depends_on": {"cnpg-migrator": {}}},
                "dgraph": {"image": "example.invalid/graph:3", "cpus": "2.0", "ports": ["8080:8080"]},
                "optional": {"profiles": ["optional"]},
            }}).encode(),
        }))

    def test_container_manager_owns_one_socket_free_project(self):
        data = spk.package(self.source, "1.15.1", 1)
        with tarfile.open(fileobj=io.BytesIO(data), mode="r:") as archive:
            info = archive.extractfile("INFO").read().decode().splitlines()
            self.assertIn('install_dep_packages="ContainerManager>=20.10.23-1432"', info)
            self.assertIn('version="1.15.1-0001"', info)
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
        self.assertEqual(set(services), {"caddy", "web-ng", "core-elx", "db-credentials", "dgraph"})
        self.assertNotIn("depends_on", services["db-credentials"])
        self.assertEqual(services["db-credentials"]["user"], "0:0")
        self.assertEqual(services["core-elx"]["user"], "10001:10001")
        self.assertEqual(services["core-elx"]["environment"],
                         ["HOST=${PUBLIC_HOST:-${TURN_EXTERNAL_HOSTNAME:-}}"])
        self.assertNotIn("ports", services["dgraph"])
        self.assertNotIn("cpus", services["dgraph"])
        self.assertEqual(services["caddy"]["ports"], ["127.0.0.1:18080:80"])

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

    def test_other_releases_do_not_receive_a_version_specific_library(self):
        source = gzip.compress(gzip.decompress(self.source).replace(b"1.15.1", b"2.33.4"))
        files = spk.project_files(source, "2.33.4")
        self.assertNotIn("serviceradar/mdex.so", files)
        self.assertNotIn("serviceradar/MDEx-LICENSE.txt", files)
        compose = yaml.safe_load(files["serviceradar/compose.yaml"])
        self.assertEqual(compose["services"]["web-ng"].get("volumes", []), [])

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
