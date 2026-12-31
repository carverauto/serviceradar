"""Exercise the DSM browser portal in the actual release packaging path."""

import io
import ipaddress
import json
from pathlib import Path
import re
import shlex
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


def parse_info(raw):
    info = {}
    for line in raw.decode().splitlines():
        match = re.fullmatch(r'([A-Za-z_][A-Za-z0-9_]*)="([^"\\]*)"', line)
        if not match:
            raise AssertionError(f"invalid INFO line: {line!r}")
        key, value = match.groups()
        if key in info:
            raise AssertionError(f"duplicate INFO key: {key}")
        info[key] = value
    return info


def wizard_descriptions(raw):
    steps = json.loads(raw)
    return [
        item["desc"]
        for step in steps
        for item in step.get("items", [])
        if isinstance(item.get("desc"), str)
    ]


def _parse_caddyfile(raw):
    stack = [[]]
    for lineno, line in enumerate(raw.decode().splitlines(), 1):
        tokens = shlex.split(line, comments=True)
        if not tokens:
            continue
        if tokens == ["}"]:
            if len(stack) == 1:
                raise AssertionError(f"unexpected closing brace on line {lineno}")
            stack.pop()
            continue
        if tokens[-1] == "{":
            children = []
            stack[-1].append((tokens[:-1], children))
            stack.append(children)
            continue
        if "{" in tokens or "}" in tokens:
            raise AssertionError(f"unsupported inline brace on line {lineno}: {line!r}")
        stack[-1].append((tokens, []))
    if len(stack) != 1:
        raise AssertionError("unclosed block in Caddyfile")
    return stack[0]


def _wildcard_match(pattern, value):
    regex = ".*".join(re.escape(part) for part in pattern.split("*"))
    return re.fullmatch(regex, value) is not None


def _host_without_port(host_header):
    if host_header.startswith("["):
        host, sep, _ = host_header[1:].partition("]")
        return host.lower() if sep else host_header.lower()
    host, _, _ = host_header.partition(":")
    return host.lower()


def _matches_predicates(predicates, path, headers):
    norm_headers = {k.lower(): v for k, v in headers.items()}
    for tokens, children in predicates:
        if children:
            raise AssertionError(f"unexpected matcher block: {tokens}")
        kind, *args = tokens
        if kind == "header":
            if len(args) == 1 and args[0].startswith("!"):
                if args[0][1:].lower() in norm_headers:
                    return False
            elif len(args) == 2:
                actual = norm_headers.get(args[0].lower())
                if actual is None or not _wildcard_match(args[1], actual):
                    return False
            else:
                raise AssertionError(f"unsupported header matcher: {tokens}")
        elif kind == "host":
            if _host_without_port(norm_headers.get("host", "")) not in {item.lower() for item in args}:
                return False
        elif kind == "path":
            if not any(_wildcard_match(pattern, path) for pattern in args):
                return False
        else:
            raise AssertionError(f"unsupported matcher directive: {tokens}")
    return True


def _matcher_specificity(predicates):
    lengths = [
        len(pattern)
        for tokens, _ in predicates
        if tokens and tokens[0] == "path"
        for pattern in tokens[1:]
    ]
    return max(lengths, default=0)


def compile_caddy_router(raw):
    blocks = _parse_caddyfile(raw)
    global_opts = None
    sites = {}
    for tokens, children in blocks:
        if tokens == []:
            if global_opts is not None:
                raise AssertionError("duplicate global options block")
            global_opts = children
        elif len(tokens) == 1:
            if tokens[0] in sites:
                raise AssertionError(f"duplicate site block: {tokens[0]}")
            sites[tokens[0]] = children
        else:
            raise AssertionError(f"unexpected top-level block: {tokens}")
    if global_opts != [(["auto_https", "off"], [])]:
        raise AssertionError(f"expected auto_https off, got {global_opts!r}")
    if list(sites) != [":80"]:
        raise AssertionError(f"expected only :80 site block, got {list(sites)!r}")

    matchers = {}
    handles = []
    for tokens, children in sites[":80"]:
        if len(tokens) == 1 and tokens[0].startswith("@"):
            if tokens[0] in matchers:
                raise AssertionError(f"duplicate matcher: {tokens[0]}")
            matchers[tokens[0]] = children
        elif tokens and tokens[0] == "handle" and len(tokens) in (1, 2):
            matcher = tokens[1] if len(tokens) == 2 else None
            handles.append((matcher, children))
        else:
            raise AssertionError(f"unexpected directive outside handle: {tokens}")

    matched = []
    fallback = []
    for matcher, body in handles:
        if matcher is None:
            fallback.append((None, body))
        elif matcher.startswith("/"):
            matched.append(([(["path", matcher], [])], body))
        elif matcher in matchers:
            matched.append((matchers[matcher], body))
        else:
            raise AssertionError(f"unknown matcher: {matcher}")
    matched.sort(key=lambda item: _matcher_specificity(item[0]), reverse=True)
    ordered = matched + fallback

    def route(path, headers):
        for predicates, body in ordered:
            if predicates is not None and not _matches_predicates(predicates, path, headers):
                continue
            outcome = {"action": None, "upstream": None, "header_up": {}, "response_headers": []}
            for tokens, sub in body:
                if tokens[0] == "header" and len(tokens) == 2 and not sub:
                    outcome["response_headers"].append(tokens[1])
                elif tokens[0] == "reverse_proxy" and len(tokens) == 2:
                    if outcome["action"] is not None:
                        raise AssertionError(f"multiple actions in handle: {body!r}")
                    outcome["action"] = "proxy"
                    outcome["upstream"] = tokens[1]
                    for sub_tokens, sub_children in sub:
                        if sub_tokens[0] != "header_up" or len(sub_tokens) != 3 or sub_children:
                            raise AssertionError(f"unsupported reverse_proxy option: {sub_tokens}")
                        outcome["header_up"][sub_tokens[1]] = sub_tokens[2]
                elif tokens[0] == "respond" and len(tokens) == 2 and not sub:
                    if outcome["action"] is not None:
                        raise AssertionError(f"multiple actions in handle: {body!r}")
                    outcome["action"] = "respond"
                    outcome["status"] = int(tokens[1])
                else:
                    raise AssertionError(f"unsupported handle directive: {tokens}")
            return outcome
        return {"action": "unmatched"}

    return route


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
        route = compile_caddy_router(config)
        for path, headers in (
            ("/users/log-in", {"Host": "nas.example.com:18443", "X-Forwarded-Proto": "https"}),
            ("/live/websocket", {
                "Host": "192.0.2.10:18443", "X-Forwarded-Proto": "https",
                "Upgrade": "websocket", "Connection": "Upgrade",
            }),
            ("/health/ready", {"Host": "nas.example.com:18443", "X-Forwarded-Proto": "https"}),
        ):
            with self.subTest(portal_path=path, headers=headers):
                self.assertEqual(route(path, headers), {
                    "action": "proxy",
                    "upstream": "web-ng:4000",
                    "header_up": {"X-Forwarded-Proto": "https"},
                    "response_headers": ["-Strict-Transport-Security"],
                })
        for host in ("127.0.0.1:18080", "127.0.0.1", "localhost:18080"):
            with self.subTest(loopback_ready=host):
                self.assertEqual(route("/health/ready", {"Host": host}), {
                    "action": "proxy",
                    "upstream": "web-ng:4000",
                    "header_up": {},
                    "response_headers": [],
                })
        for path, headers in (
            ("/", {"Host": "127.0.0.1:18080"}),
            ("/users/log-in", {"Host": "localhost:18080"}),
            ("/health/ready/extra", {"Host": "127.0.0.1:18080"}),
            ("/health/ready", {"Host": "127.0.0.1:18080", "X-Forwarded-Proto": "http"}),
            ("/health/ready", {"Host": "nas.example.com:18080"}),
            ("/users/log-in", {"Host": "nas.example.com:18443", "X-Forwarded-Proto": "http"}),
            ("/users/log-in", {"Host": "nas.example.com:18443"}),
            ("/users/log-in", {"Host": "nas.example.com:18080", "X-Forwarded-Proto": "https"}),
            ("/users/log-in", {"Host": "nas.example.com", "X-Forwarded-Proto": "https"}),
        ):
            with self.subTest(rejected_path=path, headers=headers):
                self.assertEqual(route(path, headers), {
                    "action": "respond",
                    "upstream": None,
                    "header_up": {},
                    "response_headers": [],
                    "status": 403,
                })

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
        self.assertEqual(compile_caddy_router(files[config_path])("/health/ready", {"Host": "127.0.0.1:18080"})["action"], "proxy")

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
        header = "  sl  local_address rem_address   st\n"
        for filename, local_addr, state, should_reject in (
            ("tcp", "00000000:46A0", "0A", True),
            ("tcp", "0100007F:46A0", "0A", True),
            ("tcp", "0A0200C0:46A0", "0A", False),
            ("tcp", "0200007F:46A0", "0A", False),
            ("tcp", "0100007F:46A1", "0A", False),
            ("tcp", "0100007F:46A0", "06", False),
            ("tcp", "00000000:46A0", "06", False),
            ("tcp6", "00000000000000000000000000000000:46A0", "0A", True),
            ("tcp6", "0000000000000000FFFF000000000000:46A0", "0A", True),
            ("tcp6", "0000000000000000FFFF00000100007F:46A0", "0A", True),
            ("tcp6", "00000000000000000000000001000000:46A0", "0A", False),
            ("tcp6", "0000000000000000FFFF00000A0200C0:46A0", "0A", False),
            ("tcp6", "B80D0120000000000000000001000000:46A0", "0A", False),
            ("tcp6", "00000000000000000000000000000000:46A0", "06", False),
        ):
            with self.subTest(table=filename, local=local_addr, state=state), tempfile.TemporaryDirectory() as tmp:
                remote = "00000000:0000" if filename == "tcp" else "00000000000000000000000000000000:0000"
                Path(tmp, filename).write_text(f"{header}   0: {local_addr} {remote} {state}\n")
                result = self.hook(self.default, "preinst", tmp, "INSTALL")
                if should_reject:
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn(b"18080", result.stderr)
                    self.assertFalse(Path(tmp, "data").exists())
                else:
                    self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == "__main__":
    source = Path(sys.argv[1]).read_bytes()
    version = Path(sys.argv[2]).read_text().strip()
    unittest.main(argv=sys.argv[:1])
