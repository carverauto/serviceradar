"""Exercise the DSM browser portal in the actual release packaging path."""

import io
import ipaddress
import json
from pathlib import Path
import struct
import subprocess
import sys
import tarfile
import tempfile
import unittest

import yaml

from build.packaging.synology import ingest, portal_proxy, spk


def unpack(**options):
    data = spk.package(source, version, 1, **options)
    with tarfile.open(fileobj=io.BytesIO(data)) as archive:
        return {entry.name: archive.extractfile(entry).read() for entry in archive if entry.isfile()}


def contents(files):
    with tarfile.open(fileobj=io.BytesIO(files["package.tgz"])) as payload:
        project = yaml.safe_load(payload.extractfile("serviceradar/compose.yaml"))
        return project["services"], payload.extractfile("serviceradar/docker/compose/Caddyfile").read()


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
        info = self.default["INFO"].decode().splitlines()
        for field in (
            'adminprotocol="https"', 'adminport="18443"', 'checkport="yes"',
            'install_dep_packages="ContainerManager>=20.10.23-1432:WebStation>=3.0.0-0302"',
            'install_provide_packages="WEBSTATION_SERVICE"',
        ):
            self.assertEqual(info.count(field), 1, field)
        wizard = self.default["WIZARD_UIFILES/install_uifile"]
        self.assertIn(b"18443", wizard)
        self.assertIn(b"Open", wizard)
        self.assertNotIn(b"SSH", wizard)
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
        for directive in (b"header Host *:18443", b"header X-Forwarded-Proto https",
                          b"header_up X-Forwarded-Proto https", b"header -Strict-Transport-Security",
                          b"host localhost 127.0.0.1", b"header !X-Forwarded-Proto", b"respond 403"):
            self.assertIn(directive, config)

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
                self.assertNotIn(b"WebStation", package["INFO"])
                self.assertNotIn(b"adminport", package["INFO"])
                self.assertNotIn(b"18443", package["WIZARD_UIFILES/install_uifile"])
                services, config = contents(package)
                self.assertEqual(config, original)
                self.assertEqual(services["caddy"]["ports"], ["127.0.0.1:18080:80"])

    def test_missing_caddyfile_or_mount_prevents_incomplete_portal(self):
        for files in ({}, {"serviceradar/docker/compose/Caddyfile": b"example"}):
            with self.assertRaisesRegex(ValueError, "Caddyfile"):
                portal_proxy.configure_proxy({"caddy": {}}, files)

    def hook(self, package, step, folder, status):
        env = {
            "SYNOPKG_PKGVAR": str(folder), "SYNOPKG_PKG_STATUS": status,
            "wizard_sr_password": "Example-Password", "wizard_sr_confirm": "Example-Password",
        }
        script = package["scripts/" + step].replace(b"/proc/net/", str(folder).encode() + b"/")
        return subprocess.run(["sh"], env=env, input=script, capture_output=True)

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
        with tempfile.TemporaryDirectory() as tmp:
            for filename in ("tcp", "tcp6"):
                table = Path(tmp, filename)
                table.write_text("0: 00000000:46A0 00000000:0000 0A\n")
                result = self.hook(self.default, "preinst", tmp, "INSTALL")
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(b"18080", result.stderr)
                self.assertFalse(Path(tmp, "data").exists())
                table.write_text("0: 00000000:46A0 00000000:0000 06\n")
                result = self.hook(self.default, "preinst", tmp, "INSTALL")
                self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == "__main__":
    source = Path(sys.argv[1]).read_bytes()
    version = Path(sys.argv[2]).read_text().strip()
    unittest.main(argv=sys.argv[:1])
