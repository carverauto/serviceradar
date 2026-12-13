"""The base pin watch is run against stand-ins for Docker Hub, Debian and Discord.

What is protected: a mirrored image or Dockerfile base whose Docker Hub tag
has moved, an unpinned or end-of-life Dockerfile base, a newer Debian OpenSSL
and a pinned OpenSSL gone from deb.debian.org are each named in one message; current pins produce none; an undelivered report or an
unreadable upstream fails the run; and the watch still finds the pins in this
repository's MODULE.bazel.
"""

import contextlib
import io
import json
import lzma
import tempfile
import unittest
import urllib.error
from datetime import datetime, timezone
from pathlib import Path

from build.ci import base_pin_watch as watch

ROOT = Path(__file__).resolve().parents[2]
PINNED = "sha256:" + "1" * 64
MOVED = "sha256:" + "2" * 64
OPENSSL = "3.5.10-1~deb13u1"

MODULE = f'''
oci_ext.pull(
    name = "ubuntu_noble",
    digest = "{PINNED}",
    image = "registry.carverauto.dev/mirror/library/ubuntu:24.04",
    platforms = ["linux/amd64"],
)
oci_ext.pull(
    name = "actions_runner",
    digest = "{PINNED}",
    image = "registry.carverauto.dev/mirror/actions/actions-runner",
)
[
    http_file(
        name = "elixir_openssl_" + package + "_" + arch,
        downloaded_file_path = "{{}}_{OPENSSL}_{{}}.deb".format(package, arch),
    )
    for package, arch in []
]
'''


def packages_index(version):
    stanzas = [f"Package: {p}\nVersion: {version}\nArchitecture: amd64\n" for p in watch.OPENSSL_PACKAGES]
    return lzma.compress("\n".join(stanzas).encode())


class Upstream:
    """Docker Hub tags and Debian indexes, and which deb.debian.org files exist."""

    def __init__(self, hub_digest=PINNED, security=OPENSSL, stable="3.5.9-1~deb13u1", on_mirror=True):
        self.hub_digest, self.security, self.stable, self.on_mirror = hub_digest, security, stable, on_mirror
        self.posted = []

    def fetch(self, url):
        if url.endswith("/ubuntu/tags/24.04"):
            return json.dumps({"digest": self.hub_digest, "last_updated": "2030-01-02T07:04:12Z"}).encode()
        if "/ubuntu/tags?" in url:
            return json.dumps({"results": [{"name": "noble-20291230", "digest": self.hub_digest}]}).encode()
        if url.endswith("/library/debian/tags/trixie-slim") or url.endswith("/hexpm/elixir/tags/1.20.5"):
            return json.dumps({"digest": self.hub_digest, "last_updated": "2030-01-02T07:04:12Z"}).encode()
        if "/tags?" in url:
            return json.dumps({"results": []}).encode()
        if url == watch.DEBIAN_INDEXES[0][1]:
            return packages_index(self.security)
        if url == watch.DEBIAN_INDEXES[1][1]:
            return packages_index(self.stable)
        raise AssertionError(f"unexpected fetch {url}")

    def exists(self, url):
        return self.on_mirror

    def head(self, url, headers):
        return self.hub_digest

    def post(self, webhook, content):
        self.posted.append((webhook, content))


class BasePinWatchTest(unittest.TestCase):
    def run_watch(self, upstream, environ=None, argv=None, dockerfile=None):
        workspace = tempfile.TemporaryDirectory()
        self.addCleanup(workspace.cleanup)
        module = Path(workspace.name) / "MODULE.bazel"
        module.write_text(MODULE)
        if dockerfile is not None:
            path = Path(workspace.name) / "Dockerfile"
            path.write_text(dockerfile)
            argv = ["--module", str(module), "--dockerfile", str(path)]
        environ = {"GITHUB_REPOSITORY": "o/r", watch.WEBHOOK_ENV: "https://discord.invalid/hook"} | (environ or {})
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            return watch.main(
                argv or ["--module", str(module)],
                environ,
                fetch=upstream.fetch,
                exists=upstream.exists,
                post=upstream.post,
                head=upstream.head,
            )

    def test_current_pins_send_nothing(self):
        upstream = Upstream()
        self.assertEqual(self.run_watch(upstream), 0)
        self.assertEqual(upstream.posted, [])

    def test_moved_hub_tag_is_reported_with_the_copy_command(self):
        upstream = Upstream(hub_digest=MOVED)
        self.assertEqual(self.run_watch(upstream), 0)
        [(_, content)] = upstream.posted
        self.assertIn("ubuntu_noble", content)
        self.assertIn("(noble-20291230)", content)
        self.assertIn(
            f"crane copy docker.io/library/ubuntu@{MOVED} registry.carverauto.dev/mirror/library/ubuntu:24.04-20300102",
            content,
        )
        self.assertNotIn("actions_runner", content)

    def test_newer_openssl_is_reported(self):
        upstream = Upstream(security="3.5.11-1~deb13u1")
        self.assertEqual(self.run_watch(upstream), 0)
        [(_, content)] = upstream.posted
        self.assertIn("Debian trixie-security has OpenSSL 3.5.11-1~deb13u1", content)
        self.assertIn(f"pins {OPENSSL}", content)

    def test_pinned_openssl_gone_from_the_mirror_is_reported(self):
        upstream = Upstream(on_mirror=False)
        self.run_watch(upstream)
        [(_, content)] = upstream.posted
        self.assertIn("no longer on deb.debian.org", content)

    def test_one_message_names_every_problem(self):
        upstream = Upstream(hub_digest=MOVED, security="3.5.11-1~deb13u1")
        self.run_watch(upstream)
        [(_, content)] = upstream.posted
        self.assertEqual(content.count("\n- "), 2)

    def test_moved_dockerfile_base_is_reported(self):
        upstream = Upstream(hub_digest=MOVED)
        dockerfile = f"FROM debian:trixie-slim@{PINNED}\nUSER 10001:10001\n"
        self.run_watch(Upstream(), dockerfile=dockerfile)
        self.run_watch(upstream, dockerfile=dockerfile)
        [(_, content)] = upstream.posted
        self.assertIn(f"pins debian:trixie-slim {watch.short(PINNED)}", content)
        self.assertIn(f"Bump the digest to {MOVED}.", content)

    def test_current_dockerfile_base_sends_nothing(self):
        upstream = Upstream()
        self.run_watch(upstream, dockerfile=f"FROM docker.io/library/debian:trixie-slim@{PINNED}\n")
        self.assertEqual(upstream.posted, [])

    def test_unpinned_final_stage_is_reported_but_not_a_builder(self):
        upstream = Upstream()
        self.run_watch(
            upstream,
            dockerfile=f"FROM rust:1.93 AS build\nFROM debian:trixie-slim\nCOPY --from=build /x /x\n",
        )
        [(_, content)] = upstream.posted
        self.assertIn("final stage's base debian:trixie-slim is not pinned", content)
        self.assertNotIn("rust", content)

    def test_end_of_life_stage_is_reported(self):
        upstream = Upstream()
        self.run_watch(upstream, dockerfile=f"FROM debian:bullseye-slim AS build\nFROM scratch\n")
        [(_, content)] = upstream.posted
        self.assertIn("debian:bullseye-slim is an end-of-life release (bullseye)", content)
        self.assertNotIn("not pinned", content)

    def test_arg_default_and_stage_alias_are_followed(self):
        upstream = Upstream(hub_digest=MOVED)
        dockerfile = (
            f"ARG ELIXIR=hexpm/elixir:1.20.5@{PINNED}\n"
            "FROM ${ELIXIR} AS base\n"
            "FROM base AS release\n"
        )
        self.run_watch(upstream, dockerfile=dockerfile)
        [(_, content)] = upstream.posted
        self.assertIn("pins hexpm/elixir:1.20.5", content)
        self.assertNotIn("not pinned", content)

    def test_current_base_on_another_registry_sends_nothing(self):
        upstream = Upstream()
        self.run_watch(upstream, dockerfile=f"FROM nvcr.io/nvidia/cuda:12.9.0-runtime-ubuntu24.04@{PINNED}\n")
        self.assertEqual(upstream.posted, [])

    def test_digest_without_a_tag_is_pinned_but_not_compared(self):
        upstream = Upstream()
        self.run_watch(upstream, dockerfile=f"FROM nvidia/cuda@{PINNED} AS build\nFROM ubuntu@{PINNED}\n")
        self.assertEqual(upstream.posted, [])

    def test_tag_missing_from_docker_hub_is_reported(self):
        def fetch(url):
            raise urllib.error.HTTPError(url, 404, "Not Found", {}, None)

        found = watch.image_problems(
            [{"label": "Dockerfile", "digest": PINNED, "source": "docker.io", "repository": "debian", "tag": "gone"}],
            fetch=fetch,
        )
        self.assertEqual(found, ["Dockerfile pins debian:gone, a tag docker.io does not have."])

    def test_other_registry_is_compared_with_an_anonymous_token(self):
        asked = []

        def head(url, headers):
            asked.append(headers.get("Authorization"))
            if "Authorization" not in headers:
                raise urllib.error.HTTPError(
                    url, 401, "Unauthorized",
                    {"WWW-Authenticate": 'Bearer realm="https://ghcr.io/token",service="ghcr.io",scope="repository:o/r:pull"'},
                    None,
                )
            return MOVED

        def fetch(url):
            self.assertEqual(url, "https://ghcr.io/token?service=ghcr.io&scope=repository%3Ao%2Fr%3Apull")
            return json.dumps({"token": "t"}).encode()

        image = {"label": "Dockerfile", "digest": PINNED, "source": "ghcr.io", "repository": "o/r", "tag": "1"}
        [found] = watch.image_problems([image], fetch=fetch, head=head)
        self.assertEqual(asked, [None, "Bearer t"])
        self.assertIn(f"pins ghcr.io/o/r:1 {watch.short(PINNED)}; ghcr.io/o/r:1 is {watch.short(MOVED)}.", found)
        self.assertIn(f"Bump the digest to {MOVED}.", found)

    def test_tracked_mirror_of_another_registry_gets_a_copy_command(self):
        module = f'''oci.pull(
    name = "distroless_cc",
    digest = "{PINNED}",
    image = "registry.carverauto.dev/mirror/distroless/cc-debian13",
)'''
        self.assertEqual(watch.mirrored_images(module, {}), [])
        images = watch.mirrored_images(module, {"distroless_cc": "gcr.io/distroless/cc-debian13:nonroot"})
        [found] = watch.image_problems(
            images, fetch=None, head=lambda url, headers: MOVED, today=datetime(2030, 1, 2, tzinfo=timezone.utc)
        )
        self.assertIn(
            f"crane copy gcr.io/distroless/cc-debian13@{MOVED} "
            "registry.carverauto.dev/mirror/distroless/cc-debian13:nonroot-20300102",
            found,
        )

    def test_long_report_is_split_between_lines(self):
        lines = [f"finding {n} " + "x" * 300 for n in range(20)]
        chunks = watch.messages("Header:", lines)
        self.assertGreater(len(chunks), 1)
        self.assertTrue(all(len(chunk) <= watch.MESSAGE_LIMIT for chunk in chunks))
        self.assertEqual(sum(chunk.count("\n- finding") for chunk in chunks), 20)

    def test_undelivered_report_fails(self):
        upstream = Upstream(hub_digest=MOVED)
        self.assertEqual(self.run_watch(upstream, environ={watch.WEBHOOK_ENV: ""}), 1)

    def test_unreadable_upstream_is_reported_and_fails(self):
        upstream = Upstream()
        upstream.fetch = lambda url: (_ for _ in ()).throw(OSError("unreachable"))
        self.assertEqual(self.run_watch(upstream), 1)
        [(_, content)] = upstream.posted
        self.assertIn("Could not check the pins", content)

    def test_self_test_posts_without_reading_upstream(self):
        upstream = Upstream()
        upstream.fetch = None
        self.assertEqual(self.run_watch(upstream, argv=["--module", "unused", "--self-test"]), 0)
        self.assertIn("test message", upstream.posted[0][1])


class ParsingTest(unittest.TestCase):
    def test_debian_version_order(self):
        for older, newer in [
            ("3.5.9-1~deb13u1", "3.5.10-1~deb13u1"),
            ("3.5.10-1~deb13u1", "3.5.10-1~deb13u2"),
            ("3.5.10-1~deb13u1", "3.5.10-1"),
            ("3.5.10-1", "1:3.0.0-1"),
        ]:
            self.assertEqual(watch.compare_versions(older, newer), -1, (older, newer))
            self.assertEqual(watch.compare_versions(newer, older), 1, (older, newer))
        self.assertEqual(watch.compare_versions(OPENSSL, OPENSSL), 0)

    def test_dated_mirror_tag_tracks_the_moving_tag(self):
        module = '''oci.pull(
    name = "debian_slim",
    digest = "sha256:abc",
    image = "registry.carverauto.dev/mirror/library/debian:bookworm-slim-20261123",
)'''
        [image] = watch.mirrored_images(module, {})
        self.assertEqual((image["repository"], image["tag"]), ("debian", "bookworm-slim"))

    def test_untagged_pull_needs_a_track(self):
        module = '''oci.pull(
    name = "ubuntu_noble",
    digest = "sha256:abc",
    image = "registry.carverauto.dev/mirror/library/ubuntu",
)'''
        with self.assertRaises(ValueError):
            watch.mirrored_images(module, {})
        [image] = watch.mirrored_images(module, {"ubuntu_noble": "ubuntu:24.04"})
        self.assertEqual((image["repository"], image["tag"]), ("ubuntu", "24.04"))

    def test_this_repository_pins_are_found(self):
        text = (ROOT / "MODULE.bazel").read_text()
        names = {image["label"] for image in watch.mirrored_images(text, {})}
        self.assertIn("ubuntu_noble", names)
        self.assertIsNotNone(watch.pinned_openssl(text))


    def test_references(self):
        cases = {
            "debian:trixie-slim": ("docker.io", "debian", "trixie-slim", ""),
            "docker.io/library/alpine:3.24@sha256:ab": ("docker.io", "alpine", "3.24", "sha256:ab"),
            "hexpm/elixir:1.20.5": ("docker.io", "hexpm/elixir", "1.20.5", ""),
            "registry.carverauto.dev/mirror/library/ubuntu:24.04@sha256:ab": ("docker.io", "ubuntu", "24.04", "sha256:ab"),
            "registry.carverauto.dev/mirror/distroless/cc-debian13": (None, "distroless/cc-debian13", "", ""),
            "ghcr.io/actions/actions-runner@sha256:ab": ("ghcr.io", "actions/actions-runner", "", "sha256:ab"),
            "localhost:5000/x:1": ("localhost:5000", "x", "1", ""),
        }
        for reference, expected in cases.items():
            self.assertEqual(watch.parse_reference(reference), expected, reference)


if __name__ == "__main__":
    unittest.main()
