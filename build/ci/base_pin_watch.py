#!/usr/bin/env python3
"""Report base images and OpenSSL builds that upstream has replaced.

The images build on pins that never move on their own:

  * Docker Hub base images (ubuntu, debian, alpine, ...) mirrored into
    Harbor's `mirror/library` project and pulled by digest, and
  * the Debian 13 OpenSSL that the BEAM loads from the Elixir runtime layer,
    pinned by exact version and checksum. Moving the Ubuntu base does not
    change it.

Rebuilding an image picks up no security fix from either. This program reads
the pins from the Bazel module files and posts one Discord message naming

  * each mirrored image whose Docker Hub tag now points at another digest,
  * a newer Debian trixie-security or trixie build of the pinned OpenSSL, and
  * a pinned OpenSSL build that has left deb.debian.org (fetches then rely on
    the snapshot.debian.org fallback alone).

It runs from .github/workflows/base-pin-watch.yml once a day and reports again
each day until the pins move.

The Docker Hub tag an image tracks is the tag in its `image`, without a
trailing date (`bookworm-slim-20261123` tracks `bookworm-slim`). An image
pulled without a tag needs `--track NAME=REPOSITORY:TAG`.

Environment:
  GITHUB_REPOSITORY                owner/name, named in the message
  CI_FAILURE_DISCORD_WEBHOOK_URL   where the message goes (a credential)

Exit status: 0 when every pin is current or the report was delivered; 1 when
there was something to report and it could not be delivered, or upstream
could not be read. A failed run of this watcher is itself reported by GitHub.
"""

import argparse
import json
import lzma
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request
from http.client import HTTPException

MIRROR = "registry.carverauto.dev/mirror/library/"
HUB_API = "https://hub.docker.com/v2/repositories/library/"
OPENSSL_PACKAGES = ("libssl3t64", "openssl", "openssl-provider-legacy")
DEBIAN_INDEXES = (
    ("trixie-security",
     "https://deb.debian.org/debian-security/dists/trixie-security/updates/main/binary-amd64/Packages.xz"),
    ("trixie", "https://deb.debian.org/debian/dists/trixie/main/binary-amd64/Packages.xz"),
)
DEBIAN_POOLS = (
    "https://deb.debian.org/debian-security/pool/updates/main/o/openssl/",
    "https://deb.debian.org/debian/pool/main/o/openssl/",
)
OPENSSL_TRACKER = "https://security-tracker.debian.org/tracker/source-package/openssl"
WEBHOOK_ENV = "CI_FAILURE_DISCORD_WEBHOOK_URL"
# Discord rejects a message longer than 2000 characters.
MESSAGE_LIMIT = 2000
TIMEOUT_SECONDS = 30
USER_AGENT = "base-pin-watch/1"

PULL = re.compile(r"\b(?:oci|oci_ext)\.pull\((?P<body>.*?)\n\)", re.S)
ATTRIBUTE = re.compile(r'^\s*(?P<key>name|digest|image)\s*=\s*"(?P<value>[^"]*)"', re.M)
DATED = re.compile(r"-\d{8}(?:\.\d+)?$")
# A pinned OpenSSL download: "<package>_<version>_<arch>.deb", with {}
# placeholders where the module formats the package or architecture in.
OPENSSL_PIN = re.compile(
    r'downloaded_file_path\s*=\s*"[^"_]*_(?P<version>[0-9][^"_]*~deb13u[0-9]+)_[^"]*\.deb"'
)


def mirrored_images(module_text, tracks):
    """[(name, digest, repository, tag)] for each pull from Harbor's Docker Hub mirror."""
    images = []
    for pull in PULL.finditer(module_text):
        attributes = {m["key"]: m["value"] for m in ATTRIBUTE.finditer(pull["body"])}
        image = attributes.get("image", "")
        if not image.startswith(MIRROR) or "digest" not in attributes:
            continue
        repository, _, tag = image[len(MIRROR):].partition(":")
        track = tracks.get(attributes["name"])
        if track:
            repository, _, tag = track.partition(":")
        if not tag:
            raise ValueError(
                f"{attributes['name']} has no tag to track: pass --track {attributes['name']}=REPOSITORY:TAG"
            )
        images.append((attributes["name"], attributes["digest"], repository, DATED.sub("", tag)))
    return images


def pinned_openssl(module_text):
    """The one Debian OpenSSL version the module pins, or None."""
    versions = set(OPENSSL_PIN.findall(module_text))
    if len(versions) > 1:
        raise ValueError(f"expected one pinned OpenSSL version, found {sorted(versions)}")
    return versions.pop() if versions else None


def _order(char):
    if char == "~":
        return -1
    if char.isdigit():
        return 0
    if char.isalpha():
        return ord(char)
    return ord(char) + 256


def _compare_part(left, right):
    """dpkg's comparison of one upstream-version or revision string."""
    while left or right:
        left_text = re.match(r"\D*", left).group()
        right_text = re.match(r"\D*", right).group()
        left, right = left[len(left_text):], right[len(right_text):]
        for index in range(max(len(left_text), len(right_text))):
            a = _order(left_text[index]) if index < len(left_text) else 0
            b = _order(right_text[index]) if index < len(right_text) else 0
            if a != b:
                return -1 if a < b else 1
        left_digits = re.match(r"\d*", left).group()
        right_digits = re.match(r"\d*", right).group()
        left, right = left[len(left_digits):], right[len(right_digits):]
        a, b = int(left_digits or 0), int(right_digits or 0)
        if a != b:
            return -1 if a < b else 1
    return 0


def compare_versions(left, right):
    """-1, 0 or 1, as `dpkg --compare-versions` orders two Debian versions."""

    def split(version):
        epoch, _, rest = version.partition(":") if ":" in version else ("0", "", version)
        upstream, _, revision = rest.rpartition("-") if "-" in rest else (rest, "", "0")
        return int(epoch or 0), upstream, revision

    left_epoch, left_upstream, left_revision = split(left)
    right_epoch, right_upstream, right_revision = split(right)
    if left_epoch != right_epoch:
        return -1 if left_epoch < right_epoch else 1
    return _compare_part(left_upstream, right_upstream) or _compare_part(left_revision, right_revision)


def published_versions(packages_text):
    """{package: [versions]} for the OpenSSL packages in a Debian Packages index."""
    found = {}
    for stanza in packages_text.split("\n\n"):
        fields = dict(
            line.split(": ", 1) for line in stanza.splitlines() if ": " in line and not line.startswith(" ")
        )
        if fields.get("Package") in OPENSSL_PACKAGES and "Version" in fields:
            found.setdefault(fields["Package"], []).append(fields["Version"])
    return found


def fetch(url):
    request = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
    with urllib.request.urlopen(request, timeout=TIMEOUT_SECONDS) as response:
        return response.read()


def exists(url):
    request = urllib.request.Request(url, headers={"User-Agent": USER_AGENT}, method="HEAD")
    try:
        with urllib.request.urlopen(request, timeout=TIMEOUT_SECONDS) as response:
            return response.status == 200
    except urllib.error.HTTPError as error:
        if error.code == 404:
            return False
        raise


def short(digest):
    return digest[: len("sha256:") + 12]


def image_problems(module_path, images, fetch=fetch):
    found = []
    for name, pinned, repository, tag in images:
        current = json.loads(fetch(HUB_API + f"{repository}/tags/{urllib.parse.quote(tag)}"))
        digest = current["digest"]
        if digest == pinned:
            continue
        published = (current.get("last_updated") or "")[:10]
        # A dated tag for the new digest, when Docker Hub has one, says which build it is.
        listing = json.loads(fetch(HUB_API + f"{repository}/tags?page_size=100&ordering=last_updated"))
        dated = sorted(
            r["name"]
            for r in listing.get("results", [])
            if r.get("digest") == digest and re.search(r"\d{8}", r["name"])
        )
        found.append(
            f"{name} ({module_path}) pins {repository}:{tag} {short(pinned)}; Docker Hub's "
            f"{repository}:{tag} is {short(digest)} since {published}"
            + (f" ({dated[-1]})" if dated else "")
            + f". Mirror it with `crane copy docker.io/library/{repository}@{digest} "
            f"{MIRROR}{repository}:{tag}-{published.replace('-', '')}` and bump the digest."
        )
    return found


def openssl_problems(module_path, pinned, fetch=fetch, exists=exists):
    found = []
    newest = None
    for suite, url in DEBIAN_INDEXES:
        versions = published_versions(lzma.decompress(fetch(url)).decode())
        missing = [package for package in OPENSSL_PACKAGES if package not in versions]
        if missing:
            raise KeyError(f"{suite} lists none of {', '.join(missing)}")
        for package in OPENSSL_PACKAGES:
            for version in versions[package]:
                if compare_versions(version, pinned) > 0 and (
                    newest is None or compare_versions(version, newest[0]) > 0
                ):
                    newest = (version, suite)
    if newest:
        found.append(
            f"Debian {newest[1]} has OpenSSL {newest[0]}; {module_path} pins {pinned} "
            f"({OPENSSL_TRACKER})."
        )
    if not any(exists(f"{pool}openssl_{pinned}_amd64.deb") for pool in DEBIAN_POOLS):
        found.append(
            f"OpenSSL {pinned} ({module_path}) is no longer on deb.debian.org; builds now fetch it "
            f"from snapshot.debian.org alone."
        )
    return found


def post(webhook, content):
    request = urllib.request.Request(
        webhook,
        data=json.dumps({"content": content[:MESSAGE_LIMIT], "allowed_mentions": {"parse": []}}).encode(),
        # Discord's edge refuses urllib's default agent.
        headers={"Content-Type": "application/json", "User-Agent": USER_AGENT},
        method="POST",
    )
    with urllib.request.urlopen(request, timeout=TIMEOUT_SECONDS):
        pass


def check(module_paths, tracks, fetch=fetch, exists=exists):
    found = []
    for path in module_paths:
        with open(path, encoding="utf-8") as module:
            text = module.read()
        found += image_problems(path, mirrored_images(text, tracks), fetch=fetch)
        openssl = pinned_openssl(text)
        if openssl:
            found += openssl_problems(path, openssl, fetch=fetch, exists=exists)
    return found


def main(argv, environ, fetch=fetch, exists=exists, post=post):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument(
        "--module", action="append", required=True, help="a Bazel module file with pins (repeatable)"
    )
    parser.add_argument(
        "--track",
        action="append",
        default=[],
        metavar="NAME=REPOSITORY:TAG",
        help="the Docker Hub tag a pull without a tag tracks (repeatable)",
    )
    parser.add_argument(
        "--self-test",
        action="store_true",
        help="post a test message instead of reading upstream, to prove the webhook",
    )
    args = parser.parse_args(argv)
    repository = environ.get("GITHUB_REPOSITORY", "this repository")

    read_failed = False
    if args.self_test:
        content = f"Base pin watch ({repository}): test message. The webhook works."
    else:
        try:
            tracks = dict(track.split("=", 1) for track in args.track)
            found = check(args.module, tracks, fetch=fetch, exists=exists)
        except (urllib.error.URLError, OSError, HTTPException, lzma.LZMAError, ValueError, KeyError) as error:
            print(f"could not check the pins: {type(error).__name__}: {error}", file=sys.stderr)
            found = [f"Could not check the pins ({type(error).__name__}: {error})."]
            read_failed = True
        if not found:
            print("every base image and OpenSSL pin is current")
            return 0
        content = f"Base pin watch ({repository}), pins upstream has replaced:\n" + "\n".join(
            f"- {line}" for line in found
        )
        print(content)

    webhook = environ.get(WEBHOOK_ENV, "")
    if not webhook:
        print(f"{WEBHOOK_ENV} is not set: nobody was notified", file=sys.stderr)
        return 1
    try:
        post(webhook, content)
    except (urllib.error.URLError, OSError, HTTPException) as error:
        # The URL is a credential: report the kind of failure, never the URL.
        reason = getattr(error, "code", None) or type(error).__name__
        print(f"the notification was not delivered ({reason})", file=sys.stderr)
        return 1
    return 1 if read_failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:], os.environ))
