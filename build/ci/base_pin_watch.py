#!/usr/bin/env python3
"""Report base images and OpenSSL builds that upstream has replaced.

The images build on pins that never move on their own:

  * Docker Hub base images (ubuntu, debian, alpine, ...) mirrored into
    Harbor's `mirror/library` project and pulled by digest,
  * Dockerfile FROM lines pinned by digest (`debian:trixie-slim@sha256:...`,
    or an `ARG` default a FROM uses), and
  * the Debian 13 OpenSSL that the BEAM loads from the Elixir runtime layer,
    pinned by exact version and checksum. Moving the Ubuntu base does not
    change it.

Rebuilding an image picks up no security fix from either. This program reads
the pins from the Bazel module files and posts one Discord message naming

  * each mirrored image or Dockerfile base whose Docker Hub tag now points at
    another digest,
  * a Dockerfile whose final stage is not pinned by digest (nothing would
    report it going stale), or any stage on an end-of-life release,
  * a newer Debian trixie-security or trixie build of the pinned OpenSSL, and
  * a pinned OpenSSL build that has left deb.debian.org (fetches then rely on
    the snapshot.debian.org fallback alone).

It runs from .github/workflows/base-pin-watch.yml once a day and reports again
each day until the pins move.

The Docker Hub tag an image tracks is the tag in its `image`, without a
trailing date (`bookworm-slim-20261123` tracks `bookworm-slim`). An image
pulled without a tag needs `--track NAME=REPOSITORY:TAG`. Bases on other
registries (gcr.io, ghcr.io, nvcr.io, ...) are compared through the registry
API. A Harbor mirror of a non-Docker Hub image is compared only when
`--track NAME=HOST/REPOSITORY:TAG` names its source; a digest given without
a tag is pinned but not compared.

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
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from http.client import HTTPException

MIRROR_ROOT = "registry.carverauto.dev/mirror/"
MIRROR = MIRROR_ROOT + "library/"
HUB = "docker.io"
MANIFEST_TYPES = ", ".join((
    "application/vnd.oci.image.index.v1+json",
    "application/vnd.docker.distribution.manifest.list.v2+json",
    "application/vnd.oci.image.manifest.v1+json",
    "application/vnd.docker.distribution.manifest.v2+json",
))
HUB_API = "https://hub.docker.com/v2/repositories/"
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
FROM_LINE = re.compile(
    r"^\s*FROM\s+(?:--platform=\S+\s+)?(?P<ref>\S+)(?:\s+AS\s+(?P<alias>\S+))?", re.I | re.M
)
ARG_LINE = re.compile(r"^\s*ARG\s+(?P<name>\w+)=(?P<value>\S+)", re.I)
VARIABLE = re.compile(r"\$\{(\w+)\}|\$(\w+)")
# Releases that no longer get security fixes, by tag or codename.
END_OF_LIFE = {
    "debian": ("jessie", "stretch", "buster", "bullseye"),
    "ubuntu": ("14.04", "16.04", "18.04", "20.04", "trusty", "xenial", "bionic", "focal"),
}
OPENSSL_PIN = re.compile(
    r'downloaded_file_path\s*=\s*"[^"_]*_(?P<version>[0-9][^"_]*~deb13u[0-9]+)_[^"]*\.deb"'
)


def mirrored_images(module_text, tracks):
    """Images, as image_problems takes them, for each pull from Harbor's mirror project."""
    images = []
    for pull in PULL.finditer(module_text):
        attributes = {m["key"]: m["value"] for m in ATTRIBUTE.finditer(pull["body"])}
        image = attributes.get("image", "")
        if not image.startswith(MIRROR_ROOT) or "digest" not in attributes:
            continue
        name = attributes["name"]
        mirrored = image.partition("@")[0]
        mirrored = mirrored.rsplit(":", 1)[0] if ":" in mirrored.rsplit("/", 1)[-1] else mirrored
        if name in tracks:
            source, repository, tag, _ = parse_reference(tracks[name])
        else:
            source, repository, tag, _ = parse_reference(image)
            if source is None:
                continue  # A mirror of another registry, with no --track naming its source.
        if not tag:
            raise ValueError(f"{name} has no tag to track: pass --track {name}=REPOSITORY:TAG")
        images.append({
            "label": name,
            "digest": attributes["digest"],
            "source": source,
            "repository": repository,
            "tag": DATED.sub("", tag),
            "copy_to": mirrored,
        })
    return images


def parse_reference(reference):
    """(source registry, repository, tag, digest) for an image reference.

    The source is "docker.io" for Docker Hub and Harbor's mirror of it, the
    registry host for other registries, and None for Harbor's mirror of a
    registry it does not name.
    """
    name, _, digest = reference.partition("@")
    last = name.rsplit("/", 1)[-1]
    tag = last.partition(":")[2] if ":" in last else ""
    if tag:
        name = name[: -len(tag) - 1]
    if name.startswith(MIRROR):
        return HUB, name[len(MIRROR):], tag, digest
    if name.startswith(MIRROR_ROOT):
        return None, name[len(MIRROR_ROOT):], tag, digest
    first, _, rest = name.partition("/")
    if rest and ("." in first or ":" in first or first == "localhost"):
        if first not in ("docker.io", "index.docker.io"):
            return first, rest, tag, digest
        name = rest
    if name.startswith("library/"):
        name = name[len("library/"):]
    return HUB, name, tag, digest


def dockerfile_findings(path, text):
    """([images to compare with Docker Hub], [problems]) for one Dockerfile."""
    arguments, stages, images, found = {}, {}, [], []
    final = None
    for line in text.splitlines():
        argument = ARG_LINE.match(line)
        if argument:
            arguments[argument["name"]] = argument["value"].strip("\"'")
            continue
        match = FROM_LINE.match(line)
        if not match:
            continue
        reference = VARIABLE.sub(lambda m: arguments.get(m[1] or m[2], m[0]), match["ref"])
        # A stage built FROM an earlier stage has that stage's base.
        reference = stages.get(reference, reference)
        if match["alias"]:
            stages[match["alias"]] = reference
        final = reference
        if reference.lower() == "scratch" or "$" in reference:
            continue
        source, repository, tag, digest = parse_reference(reference)
        family = repository.rsplit("/", 1)[-1]
        stale = [name for name in END_OF_LIFE.get(family, ()) if name in tag.split("-") or tag.startswith(name + ".")]
        if stale:
            found.append(f"{path}: {reference.split('@')[0]} is an end-of-life release ({stale[0]}).")
        # A digest without a tag is pinned, but names no tag to compare with.
        if digest and source and tag:
            images.append({
                "label": path,
                "digest": digest,
                "source": source,
                "repository": repository,
                "tag": DATED.sub("", tag),
                "copy_to": reference.partition("@")[0].rsplit(":", 1)[0] if reference.startswith(MIRROR) else None,
            })
    if final and final.lower() != "scratch" and "$" not in final and "@" not in final:
        found.append(
            f"{path}: the final stage's base {final} is not pinned by digest, so nothing reports it going stale."
        )
    return images, found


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


def hub_path(repository):
    return repository if "/" in repository else "library/" + repository


def head(url, headers):
    """The Docker-Content-Digest a registry answers a manifest HEAD with."""
    request = urllib.request.Request(url, headers={"User-Agent": USER_AGENT, **headers}, method="HEAD")
    with urllib.request.urlopen(request, timeout=TIMEOUT_SECONDS) as response:
        return response.headers["Docker-Content-Digest"]


def registry_digest(host, repository, tag, fetch=fetch, head=head):
    """The digest a registry's tag points at, with an anonymous token when the registry asks."""
    url = f"https://{host}/v2/{repository}/manifests/{urllib.parse.quote(tag)}"
    headers = {"Accept": MANIFEST_TYPES}
    try:
        return head(url, headers)
    except urllib.error.HTTPError as error:
        challenge = error.headers.get("WWW-Authenticate", "") if error.headers else ""
        if error.code != 401 or not challenge.startswith("Bearer "):
            raise
    params = dict(re.findall(r'(\w+)="([^"]*)"', challenge))
    query = urllib.parse.urlencode({k: params[k] for k in ("service", "scope") if k in params})
    answer = json.loads(fetch(f"{params['realm']}?{query}"))
    token = answer.get("token") or answer["access_token"]
    return head(url, {**headers, "Authorization": f"Bearer {token}"})


def image_problems(images, fetch=fetch, head=head, today=None):
    found = []
    for image in images:
        source, repository, tag, pinned = image["source"], image["repository"], image["tag"], image["digest"]
        try:
            if source == HUB:
                path = hub_path(repository)
                current = json.loads(fetch(HUB_API + f"{path}/tags/{urllib.parse.quote(tag)}"))
                digest = current["digest"]
            else:
                digest = registry_digest(source, repository, tag, fetch=fetch, head=head)
        except urllib.error.HTTPError as error:
            if error.code != 404:
                raise
            found.append(f"{image['label']} pins {repository}:{tag}, a tag {source} does not have.")
            continue
        if digest == pinned:
            continue
        upstream = f"{repository}:{tag}" if source == HUB else f"{source}/{repository}:{tag}"
        if source == HUB:
            published = (current.get("last_updated") or "")[:10]
            # A dated tag for the new digest, when Docker Hub has one, says which build it is.
            listing = json.loads(fetch(HUB_API + f"{path}/tags?page_size=100&ordering=last_updated"))
            dated = sorted(
                r["name"]
                for r in listing.get("results", [])
                if r.get("digest") == digest and re.search(r"\d{8}", r["name"])
            )
            since = f" since {published}" + (f" ({dated[-1]})" if dated else "")
            stamp = published.replace("-", "")
            origin = f"docker.io/{path}"
        else:
            since = ""
            stamp = (today or datetime.now(timezone.utc)).strftime("%Y%m%d")
            origin = f"{source}/{repository}"
        if image.get("copy_to"):
            action = f"Mirror it with `crane copy {origin}@{digest} {image['copy_to']}:{tag}-{stamp}` and bump the digest."
        else:
            action = f"Bump the digest to {digest}."
        found.append(
            f"{image['label']} pins {upstream} {short(pinned)}; {upstream} is {short(digest)}{since}. {action}"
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
        data=json.dumps({"content": content, "allowed_mentions": {"parse": []}}).encode(),
        # Discord's edge refuses urllib's default agent.
        headers={"Content-Type": "application/json", "User-Agent": USER_AGENT},
        method="POST",
    )
    with urllib.request.urlopen(request, timeout=TIMEOUT_SECONDS):
        pass


def tracked_dockerfiles():
    """Every Dockerfile git tracks in the current checkout."""
    listed = subprocess.run(["git", "ls-files", "-z"], check=True, capture_output=True, text=True).stdout
    return sorted(path for path in listed.split("\0") if path and "Dockerfile" in path.rsplit("/", 1)[-1])


def messages(header, lines):
    """The report split into Discord messages, each within MESSAGE_LIMIT, breaking between lines."""
    chunks, current = [], header
    for line in lines:
        line = f"- {line}"[: MESSAGE_LIMIT - len(header) - 1]
        if len(current) + 1 + len(line) > MESSAGE_LIMIT:
            chunks.append(current)
            current = header + " (continued)"
        current += "\n" + line
    return chunks + [current]


def check(module_paths, tracks, dockerfiles=(), fetch=fetch, exists=exists, head=head):
    found = []
    for path in module_paths:
        with open(path, encoding="utf-8") as module:
            text = module.read()
        images = mirrored_images(text, tracks)
        for image in images:
            image["label"] = f"{image['label']} ({path})"
        found += image_problems(images, fetch=fetch, head=head)
        openssl = pinned_openssl(text)
        if openssl:
            found += openssl_problems(path, openssl, fetch=fetch, exists=exists)
    for path in dockerfiles:
        with open(path, encoding="utf-8") as dockerfile:
            images, problems = dockerfile_findings(path, dockerfile.read())
        found += problems + image_problems(images, fetch=fetch, head=head)
    return found


def main(argv, environ, fetch=fetch, exists=exists, post=post, head=head):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument(
        "--module", action="append", required=True, help="a Bazel module file with pins (repeatable)"
    )
    parser.add_argument(
        "--track",
        action="append",
        default=[],
        metavar="NAME=[HOST/]REPOSITORY:TAG",
        help="the upstream tag a pull tracks, when its image does not name one (repeatable)",
    )
    parser.add_argument(
        "--dockerfile", action="append", default=[], help="a Dockerfile to check (repeatable)"
    )
    parser.add_argument(
        "--all-dockerfiles", action="store_true", help="check every Dockerfile git tracks"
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
        contents = [f"Base pin watch ({repository}): test message. The webhook works."]
    else:
        try:
            tracks = dict(track.split("=", 1) for track in args.track)
            dockerfiles = args.dockerfile + (tracked_dockerfiles() if args.all_dockerfiles else [])
            found = check(args.module, tracks, dockerfiles, fetch=fetch, exists=exists, head=head)
        except (
            urllib.error.URLError, OSError, HTTPException, lzma.LZMAError, ValueError, KeyError,
            subprocess.CalledProcessError,
        ) as error:
            print(f"could not check the pins: {type(error).__name__}: {error}", file=sys.stderr)
            found = [f"Could not check the pins ({type(error).__name__}: {error})."]
            read_failed = True
        if not found:
            print("every base image, Dockerfile base and OpenSSL pin is current")
            return 0
        contents = messages(f"Base pin watch ({repository}), base images and OpenSSL to update:", found)
        print("\n".join(contents))

    webhook = environ.get(WEBHOOK_ENV, "")
    if not webhook:
        print(f"{WEBHOOK_ENV} is not set: nobody was notified", file=sys.stderr)
        return 1
    try:
        for content in contents:
            post(webhook, content)
    except (urllib.error.URLError, OSError, HTTPException) as error:
        # The URL is a credential: report the kind of failure, never the URL.
        reason = getattr(error, "code", None) or type(error).__name__
        print(f"the notification was not delivered ({reason})", file=sys.stderr)
        return 1
    return 1 if read_failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:], os.environ))
