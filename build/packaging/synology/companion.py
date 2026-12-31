"""Package a verified agent seed and DSM release supervisor for Package Center."""

import argparse
import gzip
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile

from python.runfiles import runfiles

from build.packaging.synology.spk import pack


UNIT = "pkguser-ServiceRadarAgent.service"
HELPER = "/usr/local/bin/serviceradar-agent-updater"
PRIVATE = "/var/packages/ServiceRadarAgent/var/private"
MAPPING = "/var/lib/serviceradar"
SEED_NAME = "bin/serviceradar-agent-seed"
HELPER_NAME = "bin/serviceradar-agent-updater"

SERVICE = f"""[Unit]
Description=ServiceRadar native host agent

[Service]
Type=simple
WorkingDirectory={PRIVATE}
UMask=0077
ExecStart={HELPER} supervise
Restart=no
TimeoutStopSec=40
KillMode=mixed
"""

# DSM requires executable lifecycle hooks inside the SPK. Only the administrator
# can provision the two compatibility paths used by published Linux agents.
def hooks(helper_hash):
    init = f"""#!/bin/sh
set -eu
umask 077
test ! -L {PRIVATE}
if [ ! -d {PRIVATE} ]; then mkdir -m 700 {PRIVATE}; fi
test "$(stat -c '%u:%a' {PRIVATE})" = "$(id -u):700"
"""
    guard = f"""
if [ -e {MAPPING} ] || [ -L {MAPPING} ]; then
    test "$(readlink {MAPPING})" = "{PRIVATE}" || exit 1
fi
if [ -e {HELPER} ] || [ -L {HELPER} ]; then
    test ! -L {HELPER} && test -f {HELPER} || exit 1
    test "$(stat -c '%u:%a' {HELPER})" = "0:755" || exit 1
    echo '{helper_hash}  {HELPER}' | sha256sum -c - >/dev/null || exit 1
fi
"""
    control = f"""#!/bin/sh
set -eu
ctl=/usr/syno/bin/synosystemctl
case "$1" in
    start)
        test -x {HELPER} && test -r {PRIVATE}/config/agent.json || exit 1
        test "$(readlink {MAPPING})" = "{PRIVATE}" || exit 1
{guard}
        "$ctl" start {UNIT}
        ;;
    stop) "$ctl" stop {UNIT} ;;
    status)
        test "$("$ctl" get-active-status {UNIT})" = active || exit 3
        ;;
    prestart|prestop) exit 0 ;;
    *) exit 1 ;;
esac
"""
    check = ("#!/bin/sh\nset -eu\n" + guard).encode()
    return {
        "scripts/preinst": check,
        "scripts/preupgrade": check,
        "scripts/postinst": init.encode(),
        "scripts/postupgrade": init.encode(),
        "scripts/preuninst": b"#!/bin/sh\nexit 0\n",
        "scripts/postuninst": b"#!/bin/sh\nexit 0\n",
        "scripts/start-stop-status": control.encode(),
    }


def package(seed, helper, version, revision):
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version) or not 1 <= revision <= 9999:
        raise ValueError("expected a stable release and revision 1..9999")
    info = f'''package="ServiceRadarAgent"
displayname="ServiceRadar Agent"
version="{version}-{revision:04d}"
arch="x86_64"
os_min_ver="7.2.1-69057"
maintainer="Carver Automation"
description="Native monitoring agent with signed updates. Complete enrollment and host setup before starting."
startable="yes"
'''
    binaries = {SEED_NAME: seed, HELPER_NAME: helper}
    members = {
        "INFO": info.encode(),
        "conf/resource": json.dumps({"systemd-user-unit": {}}).encode(),
        "conf/privilege": json.dumps({"defaults": {"run-as": "package"}}).encode(),
        f"conf/systemd/{UNIT}": SERVICE.encode(),
        "package.tgz": gzip.compress(pack(binaries, executables=binaries), compresslevel=1, mtime=0),
        **hooks(hashlib.sha256(helper).hexdigest()),
    }
    for icon in ("PACKAGE_ICON.PNG", "PACKAGE_ICON_256.PNG"):
        members[icon] = Path(__file__).with_name(icon).read_bytes()
    return pack(members)


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("archive", type=Path, help="signed Linux amd64 agent tarball alongside its manifest and signature")
    parser.add_argument("--revision", type=int, default=1)
    args = parser.parse_args()
    locator = runfiles.Create()

    def data(key):
        return Path(locator.Rlocation(os.environ[key]))

    directory = args.archive.parent
    manifest = directory / "serviceradar-agent-release-manifest.json"
    with tempfile.TemporaryDirectory(dir=directory) as tmp:
        seed = Path(tmp) / "seed"
        result = subprocess.run([
            data("DSM_SEED"), "--archive", args.archive,
            "--manifest", manifest, "--signature", manifest.with_suffix(".sig"),
            "--key", data("AGENT_RELEASE_KEY_PATH"), "--output", seed,
        ], capture_output=True, text=True, check=False)
        if result.returncode:
            parser.error(result.stderr.strip() or "seed verification failed")
        version = result.stdout.strip()
        helper = data("DSM_AGENT").read_bytes()
        try:
            payload = package(seed.read_bytes(), helper, version, args.revision)
        except ValueError as error:
            parser.error(str(error))
        name = f"ServiceRadarAgent-{version}-{args.revision:04d}.spk"
        staged = Path(tmp) / name
        staged.write_bytes(payload)
        checksum = staged.with_suffix(".spk.sha256")
        checksum.write_text(f"{hashlib.sha256(payload).hexdigest()}  {name}\n")
        output = directory / name
        staged.replace(output)
        checksum.replace(directory / checksum.name)
        print(output)
        print("Updater SHA-256", hashlib.sha256(helper).hexdigest())


if __name__ == "__main__":
    main()
