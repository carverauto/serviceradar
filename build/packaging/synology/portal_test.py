"""Exercise the DSM browser portal in the actual release packaging path."""

import errno
import http.server
import io
import ipaddress
import json
from pathlib import Path
import shlex
import socket
import struct
import subprocess
import sys
import tarfile
import tempfile
import threading
import unittest

import yaml

from build.packaging.synology import ingest, portal_proxy, spk
from build.packaging.synology.spk_test_helpers import parse_info


def unpack(**options):
    data = spk.package(source, version, 1, **options)
    with tarfile.open(fileobj=io.BytesIO(data)) as archive:
        return {entry.name: archive.extractfile(entry).read() for entry in archive if entry.isfile()}


def contents(files):
    with tarfile.open(fileobj=io.BytesIO(files["package.tgz"])) as payload:
        project = yaml.safe_load(payload.extractfile("serviceradar/compose.yaml"))
        return project["services"], payload.extractfile("serviceradar/docker/compose/Caddyfile").read()


def wizard_descriptions(raw):
    steps = json.loads(raw)
    return [
        item["desc"]
        for step in steps
        for item in step.get("items", [])
        if isinstance(item.get("desc"), str)
    ]


def directives(raw):
    """Group the active directives by their enclosing blocks, without simulating Caddy."""
    blocks = []
    for line in raw.decode().splitlines():
        tokens = shlex.split(line, comments=True)
        if not tokens:
            continue
        if tokens == ["}"]:
            blocks.pop()
        elif tokens[-1] == "{":
            blocks.append(" ".join(tokens[:-1]))
        else:
            yield (*blocks, " ".join(tokens))
    if blocks:
        raise AssertionError(f"unclosed Caddyfile blocks: {blocks}")


class PortalTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.default = unpack()
        cls.private = unpack(private_web=True)

    def test_dsm_package_center_icons(self):
        for name, size in (("PACKAGE_ICON.PNG", 64), ("PACKAGE_ICON_256.PNG", 256)):
            with self.subTest(name=name):
                header = self.default[name][:24]
                self.assertEqual(header[:16], b"\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR")
                self.assertEqual(struct.unpack(">II", header[16:]), (size, size))

    def test_default_dsm_link_and_gateway_reach_only_the_loopback_web_port(self):
        info = parse_info(self.default["INFO"])
        self.assertEqual(info["adminprotocol"], "https")
        self.assertEqual(info["adminport"], "18443")
        self.assertEqual(info["checkport"], "yes")
        self.assertEqual(
            info["install_dep_packages"].split(":"),
            ["ContainerManager>=20.10.23-1432", "WebStation>=3.0.0-0302"],
        )
        self.assertEqual(info["install_provide_packages"], "WEBSTATION_SERVICE")
        self.assertIn("HTTPS", info["description"])
        self.assertIn("18443", info["description"])
        descriptions = "\n".join(wizard_descriptions(self.default["WIZARD_UIFILES/install_uifile"]))
        self.assertIn("Web Station", descriptions)
        self.assertIn("HTTPS", descriptions)
        self.assertIn("18443", descriptions)
        self.assertIn("Open", descriptions)
        self.assertNotIn("SSH", descriptions)
        self.assertNotIn("18080", descriptions)
        worker = json.loads(self.default["conf/resource"])["webservice"]
        service, = worker["services"]
        link, = worker["portals"]
        self.assertEqual(link["type"], "server")
        self.assertEqual(link["service"], service["service"])
        self.assertTrue(link["app"])
        self.assertEqual(link["https_port"], [18443])
        self.assertNotIn("http_port", link)
        self.assertEqual(service["type"], "reverse_proxy")
        self.assertTrue(service["support_server"])
        self.assertFalse(service["support_alias"])
        self.assertEqual(service["proxy_target"], "http://127.0.0.1:18080")
        self.assertEqual(service["proxy_http_version"], 1)
        self.assertCountEqual([(h["name"], h["value"]) for h in service["proxy_headers"]], [
            ("Host", "$http_host"), ("X-Forwarded-Proto", "$scheme"),
            ("Upgrade", "$http_upgrade"), ("Connection", "$connection_upgrade"),
        ])
        services, config = contents(self.default)
        self.assertEqual({k: v["ports"] for k, v in services.items() if "ports" in v},
                         {"caddy": ["127.0.0.1:18080:80"]})
        env = services["web-ng"]["environment"]
        self.assertEqual([v for v in env if v.startswith("PHX_CHECK_ORIGIN=")], ["PHX_CHECK_ORIGIN=true"])
        self.assert_portal_routes(config)

    def assert_portal_routes(self, config):
        # Verify the association of each matcher with its action. The portal
        # has no path constraint so both login and WebSockets reach Phoenix.
        self.assertCountEqual(directives(config), [
            ("", "auto_https off"),
            (":80", "@portal", "header Host *:18443"),
            (":80", "@portal", "header X-Forwarded-Proto https"),
            (":80", "handle @portal", "header -Strict-Transport-Security"),
            (":80", "handle @portal", "reverse_proxy web-ng:4000", "header_up X-Forwarded-Proto https"),
            (":80", "@loopback", "host localhost 127.0.0.1"),
            (":80", "@loopback", "path /health/ready"),
            (":80", "@loopback", "header !X-Forwarded-Proto"),
            (":80", "handle @loopback", "reverse_proxy web-ng:4000"),
            (":80", "handle", "respond 403"),
        ])

    def test_custom_builds_keep_existing_web_behavior(self):
        lan = str(ipaddress.IPv4Network("10.0.0.0/8")[37])
        with tarfile.open(fileobj=io.BytesIO(source)) as archive:
            original = archive.extractfile("serviceradar/docker/compose/Caddyfile").read()
        for options in (
            {"private_web": True}, {"native_agent": True},
            {"agent_host": "agent.example.com", "lan_ip": lan},
            {"listeners": ingest.Listeners(syslog=5514), "lan_ip": lan},
        ):
            with self.subTest(options=options):
                package = unpack(**options)
                self.assertNotIn("webservice", json.loads(package["conf/resource"]))
                info = parse_info(package["INFO"])
                self.assertEqual(info["install_dep_packages"].split(":"), ["ContainerManager>=20.10.23-1432"])
                for key in ("install_provide_packages", "adminprotocol", "adminport", "checkport"):
                    self.assertNotIn(key, info)
                self.assertIn("18080", info["description"])
                self.assertNotIn("18443", info["description"])
                descriptions = "\n".join(wizard_descriptions(package["WIZARD_UIFILES/install_uifile"]))
                self.assertIn("18080", descriptions)
                self.assertNotIn("18443", descriptions)
                self.assertNotIn("Web Station", descriptions)
                services, config = contents(package)
                self.assertEqual(config, original)
                self.assertEqual(services["caddy"]["ports"], ["127.0.0.1:18080:80"])

    def test_missing_caddyfile_or_mount_prevents_incomplete_portal(self):
        mount = "./docker/compose/Caddyfile:/etc/caddy/Caddyfile:ro"
        config_path = "serviceradar/docker/compose/Caddyfile"
        for label, volumes, files in (
            ("missing file with read-only mount", [mount], {}),
            ("directory entry with read-only mount", [mount], {config_path: None}),
            ("present file without mount", [], {config_path: b"example"}),
            ("present file with writable mount", ["./docker/compose/Caddyfile:/etc/caddy/Caddyfile"],
             {config_path: b"example"}),
        ):
            with self.subTest(case=label), self.assertRaisesRegex(ValueError, "Caddyfile"):
                portal_proxy.configure_proxy(
                    {"caddy": {"volumes": list(volumes)}, "web-ng": {"environment": []}},
                    dict(files),
                )
        services = {"caddy": {"volumes": [mount]}, "web-ng": {"environment": []}}
        files = {config_path: b"example"}
        portal_proxy.configure_proxy(services, files)
        self.assertEqual(services["web-ng"]["environment"], ["PHX_CHECK_ORIGIN=true"])
        self.assert_portal_routes(files[config_path])

    def hook(self, package, step, folder, status, *, port=None):
        env = {
            "SYNOPKG_PKGVAR": str(folder), "SYNOPKG_PKG_STATUS": status,
            "wizard_sr_password": "Example-Password", "wizard_sr_confirm": "Example-Password",
        }
        script = package["scripts/" + step]
        if port is not None:
            endpoint = b"http://127.0.0.1:18080/health/ready"
            self.assertIn(endpoint, script)
            script = script.replace(endpoint, f"http://127.0.0.1:{port}/health/ready".encode())
        return subprocess.run(["sh"], env=env, input=script, capture_output=True, timeout=10)

    def test_existing_or_retained_data_cannot_silently_change_access(self):
        for same, other in ((self.default, self.private), (self.private, self.default)):
            with tempfile.TemporaryDirectory() as tmp:
                result = self.hook(same, "postinst", tmp, "INSTALL")
                self.assertEqual(result.returncode, 0, result.stderr)
                for step in ("preupgrade", "preinst", "postinst"):
                    result = self.hook(same, step, tmp, "UPGRADE")
                    self.assertEqual(result.returncode, 0, result.stderr)
                    for status in ("UPGRADE", "INSTALL"):
                        result = self.hook(other, step, tmp, status)
                        self.assertNotEqual(result.returncode, 0, (step, status))
                        self.assertIn(b"Existing ServiceRadar data", result.stderr)
                marker = Path(tmp, "data", ".web-portal")
                self.assertEqual(marker.is_dir(), same is self.default)
                if not marker.exists():
                    marker.symlink_to(Path(tmp, "data", "bootstrap"))
                    self.assertNotEqual(self.hook(self.default, "preupgrade", tmp, "UPGRADE").returncode, 0)

    def test_fresh_install_rejects_busy_backend_before_portal_registration(self):
        class UnrelatedService(http.server.BaseHTTPRequestHandler):
            def do_HEAD(self):
                self.send_response(404)
                self.end_headers()

            def log_message(self, *args):
                pass

        with tempfile.TemporaryDirectory() as tmp:
            with http.server.HTTPServer(("127.0.0.1", 0), UnrelatedService) as server:
                thread = threading.Thread(target=server.serve_forever, daemon=True)
                thread.start()
                try:
                    result = self.hook(self.default, "preinst", tmp, "INSTALL", port=server.server_port)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn(b"18080", result.stderr)
                    self.assertFalse(Path(tmp, "data").exists())
                finally:
                    server.shutdown()
                    thread.join(timeout=5)

    def test_fresh_install_accepts_unused_ipv4_backend(self):
        with socket.socket() as reserve, tempfile.TemporaryDirectory() as tmp:
            reserve.bind(("127.0.0.1", 0))
            result = self.hook(self.default, "preinst", tmp, "INSTALL", port=reserve.getsockname()[1])
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_only_dual_stack_wildcard_blocks_ipv4_backend(self):
        if not socket.has_ipv6:
            self.skipTest("IPv6 is unavailable")
        for ipv6_only in (True, False):
            with self.subTest(ipv6_only=ipv6_only):
                try:
                    listener = self.enterContext(socket.socket(socket.AF_INET6))
                    listener.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, int(ipv6_only))
                    listener.bind(("::", 0))
                    listener.listen()
                except OSError as exc:
                    if exc.errno in (errno.EAFNOSUPPORT, errno.EPROTONOSUPPORT, errno.ENOPROTOOPT, errno.EADDRNOTAVAIL):
                        self.skipTest(f"IPv6 wildcard sockets unavailable: {exc}")
                    raise
                port = listener.getsockname()[1]
                with socket.socket() as reserve, tempfile.TemporaryDirectory() as tmp:
                    if ipv6_only:
                        # Reserve the IPv4 port without accepting connections.
                        reserve.bind(("127.0.0.1", port))
                    result = self.hook(self.default, "preinst", tmp, "INSTALL", port=port)
                    if ipv6_only:
                        self.assertEqual(result.returncode, 0, result.stderr)
                    else:
                        # A service can accept connections without answering HTTP.
                        self.assertNotEqual(result.returncode, 0)
                        self.assertIn(b"18080", result.stderr)


if __name__ == "__main__":
    source = Path(sys.argv[1]).read_bytes()
    version = Path(sys.argv[2]).read_text().strip()
    unittest.main(argv=sys.argv[:1])
