"""Wrap a checksummed ServiceRadar Compose release in a DSM Package Center SPK."""

import argparse
import gzip
import hashlib
import io
import json
import os
from pathlib import Path, PurePosixPath
import re
import tarfile

import yaml
from python.runfiles import runfiles

from build.packaging.synology import wizard


# Container Manager owns the project. The package account needs no Docker access.
STATUS = b"""#!/bin/sh
case "$1" in
    start|stop|prestart|prestop) exit 0 ;;
    status)
        /usr/bin/curl -fsS --max-time 5 -o /dev/null http://127.0.0.1:18080/health/ready && exit 0
        exit 3 ;;
    *) exit 1 ;;
esac
"""


def pack(files):
    output = io.BytesIO()
    with tarfile.open(fileobj=output, mode="w") as archive:
        for name, content in sorted(files.items()):
            item = tarfile.TarInfo(name)
            if content is None:
                item.type = tarfile.DIRTYPE
                item.mode = 0o755
                archive.addfile(item)
            else:
                item.mode = 0o755 if name.startswith("scripts/") or name.endswith(".sh") else 0o644
                item.size = len(content)
                archive.addfile(item, io.BytesIO(content))
    return output.getvalue()


def install_mdex(files, web):
    # The standard NIF can SIGILL before the web endpoint starts on non-AVX
    # CPUs. Mount upstream's same-version portable build at Rustler's path.
    archive = runfiles.Create().Rlocation(os.environ["MDEX_LEGACY"])
    name = "libmdex_native_nif-v0.3.6-nif-2.15-x86_64-unknown-linux-gnu"
    with tarfile.open(archive, "r:gz") as native:
        files["serviceradar/mdex.so"] = native.extractfile(name + "--legacy_cpu.so").read()
    files["serviceradar/MDEx-LICENSE.txt"] = Path(__file__).with_name("MDEx-LICENSE.txt").read_bytes()
    web.setdefault("volumes", []).append(
        f"./mdex.so:/app/lib/mdex_native-0.3.6/priv/native/{name}.so:ro"
    )


def project_files(data, version):
    files = {}
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as archive:
        for item in archive:
            path = PurePosixPath(item.name)
            if not path.is_relative_to("serviceradar") or ".." in path.parts:
                raise ValueError(f"invalid archive path: {path}")
            if not (item.isfile() or item.isdir()) or item.name in files:
                raise ValueError(f"invalid archive member: {path}")
            files[item.name] = archive.extractfile(item).read() if item.isfile() else None
    # Unprivileged listeners cannot use the reserved syslog port on DSM.
    flowgger = "serviceradar/docker/compose/flowgger.docker.toml"
    files[flowgger] = files[flowgger].replace(b'"0.0.0.0:514"', b'"0.0.0.0:1514"')
    project = yaml.safe_load(files.pop("serviceradar/docker-compose.yml"))
    services = project["services"]
    if not services["core-elx"]["image"].endswith(":v" + version):
        raise ValueError("release version and core image differ")
    # Fresh installations have no PG16 data. Never grant containers the NAS socket.
    del services["cnpg-migrator"]
    for name, service in list(services.items()):
        if service.get("profiles"):
            del services[name]
            continue
        # DSM reads Compose warnings as container IDs. An unset optional TURN
        # hostname must render silently even inside nested substitutions.
        env = service.get("environment")
        if isinstance(env, list):
            service["environment"] = [
                entry.replace("${TURN_EXTERNAL_HOSTNAME}", "${TURN_EXTERNAL_HOSTNAME:-}")
                for entry in env
            ]
        dependencies = service.get("depends_on", {})
        dependencies.pop("cnpg-migrator", None)
        if not dependencies:
            service.pop("depends_on", None)
        # DSM kernels without CFS quota support reject NanoCPUs at creation.
        service.pop("cpus", None)
        # Container Manager replaces omitted image users with the package UID.
        # Preserve the release images' container users for shared volume access.
        if "user" not in service:
            if service["image"].startswith(("alpine:", "nats:", "${DGRAPH_IMAGE:-dgraph/standalone:")):
                service["user"] = "0:0"
            else:
                service["user"] = "10001:10001"
        service.pop("ports", None)
        if "build" in service or ":latest" in service["image"]:
            raise ValueError(f"{name}: expected a release image")
        for index, mount in enumerate(service.get("volumes", [])):
            source = mount if isinstance(mount, str) else mount.get("source", "")
            if "docker.sock" in source:
                raise ValueError(f"{name}: Docker socket mount")
            if isinstance(mount, str) and mount.startswith("./logs:"):
                service["volumes"][index] = "logs:" + mount.split(":", 1)[1]
    if version == "1.15.1":
        if not services["web-ng"]["image"].endswith(":v" + version):
            raise ValueError("release version and web image differ")
        install_mdex(files, services["web-ng"])
    wizard.configure_worker(files, services["config-updater"])
    services["caddy"]["ports"] = ["127.0.0.1:18080:80"]
    files["serviceradar/compose.yaml"] = yaml.safe_dump(project, sort_keys=False).encode()
    return files


def package(source, version, revision):
    project = project_files(source, version)
    payload = gzip.compress(pack(project), mtime=0)
    resource = {"docker-project": {"projects": [{
        "name": "serviceradar",
        "path": "serviceradar",
        "build_params": {"build": False, "force_recreate": True},
    }]}}
    info = f'''package="ServiceRadar"
displayname="ServiceRadar"
version="{version}-{revision:04d}"
arch="x86_64"
os_min_ver="7.2.1-69057"
maintainer="Carver Automation"
description="ServiceRadar monitoring stack for Container Manager. Access via an SSH tunnel on port 18080."
install_dep_packages="ContainerManager>=20.10.23-1432"
startable="yes"
'''
    members = {
        "INFO": info.encode(),
        "PACKAGE_ICON.PNG": Path(__file__).with_name("PACKAGE_ICON.PNG").read_bytes(),
        "PACKAGE_ICON_256.PNG": Path(__file__).with_name("PACKAGE_ICON_256.PNG").read_bytes(),
        "WIZARD_UIFILES/install_uifile": wizard.install_ui(),
        "scripts/preinst": wizard.VALIDATE,
        "scripts/postinst": wizard.POSTINST,
        "package.tgz": payload,
        "conf/resource": json.dumps(resource).encode(),
        "conf/privilege": json.dumps({"defaults": {"run-as": "package"}}).encode(),
        "scripts/start-stop-status": STATUS,
    }
    for step in ("preuninst", "postuninst", "preupgrade", "postupgrade"):
        members["scripts/" + step] = b"#!/bin/sh\nexit 0\n"
    return pack(members)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("--revision", type=int, default=1)
    args = parser.parse_args()
    source = args.archive
    match = re.fullmatch(r"serviceradar-compose-(\d+\.\d+\.\d+)\.tar\.gz", source.name)
    if not match or not 1 <= args.revision <= 9999:
        parser.error("expected stable release filename and revision 1..9999")
    data = source.read_bytes()
    checksum = source.with_name(source.name + ".sha256").read_text().split()
    if checksum != [hashlib.sha256(data).hexdigest(), source.name]:
        parser.error("invalid release archive checksum")
    version = match[1]
    output = source.with_name(f"ServiceRadar-{version}-{args.revision:04d}.spk")
    content = package(data, version, args.revision)
    output.write_bytes(content)
    output.with_suffix(".spk.sha256").write_text(f"{hashlib.sha256(content).hexdigest()}  {output.name}\n")
    print(output)


if __name__ == "__main__":
    main()
