"""Wrap a checksummed ServiceRadar Compose release in a DSM Package Center SPK."""

import argparse
import base64
import gzip
import hashlib
import io
import ipaddress
import json
import os
from pathlib import Path, PurePosixPath
import re
import tarfile

import yaml

from build.packaging.synology import ingest, portal, portal_proxy, wizard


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


def pack(files, *, executables=()):
    output = io.BytesIO()
    with tarfile.open(fileobj=output, mode="w") as archive:
        for name, content in sorted(files.items()):
            item = tarfile.TarInfo(name)
            if content is None:
                item.type = tarfile.DIRTYPE
                item.mode = 0o755
                archive.addfile(item)
            else:
                item.mode = 0o755 if name in executables or name.startswith("scripts/") or name.endswith(".sh") else 0o644
                item.size = len(content)
                archive.addfile(item, io.BytesIO(content))
    return output.getvalue()


def install_mdex(files, web):
    from python.runfiles import runfiles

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


PERSISTENT_PATHS = {
    "logs": "logs",
    "docker/compose/rules/device-enrichment": "device-enrichment-rules",
}


def _validate_volume(key, volumes):
    if not isinstance(key, str) or not wizard.DATA_KEY_RE.fullmatch(key) or key not in volumes:
        raise ValueError(f"unknown data mount: {key}")
    if (volumes[key] or {}).keys() - {"name"}:
        raise ValueError(f"unsupported volume options: {key}")


def bind_storage(project):
    """Resolve the release's volume sources under DSM's persistent package path."""
    volumes = project.pop("volumes")
    services = project["services"]
    for name, service in services.items():
        mounts = service.get("volumes", [])
        for index, mount in enumerate(mounts):
            if isinstance(mount, dict):
                # Only the telemetry writer uses a subdirectory of the shared volume.
                target = "/etc/serviceradar/cnpg"
                expected = {
                    "type": "volume",
                    "source": wizard.WRITER_VOLUME,
                    "target": target,
                    "read_only": True,
                    "volume": {"subpath": "writer"},
                }
                if name != "telemetry-writer" or mount != expected or mount["read_only"] is not True:
                    raise ValueError("unsupported Compose volume mount")
                _validate_volume(wizard.WRITER_VOLUME, volumes)
                mounts[index] = f"{wizard.DATA_ROOT}/{wizard.WRITER_DIR}:{target}:ro"
                continue
            if not isinstance(mount, str):
                raise ValueError("expected Compose mount syntax")
            # Resolve the release defaults, keeping seed files in the package.
            mount = re.sub(r"^\$\{[A-Z_]+:-([^}]+)\}:", r"\1:", mount)
            key, sep, target = mount.partition(":")
            if not sep or not target.startswith("/"):
                raise ValueError(f"invalid mount syntax: {mount}")
            if key.startswith("./"):
                rel = PurePosixPath(key)
                if not rel.parts or ".." in rel.parts:
                    raise ValueError(f"invalid relative mount: {key}")
                mapped = PERSISTENT_PATHS.get(rel.as_posix())
                mounts[index] = f"{wizard.DATA_ROOT}/{mapped}:{target}" if mapped else mount
                continue
            _validate_volume(key, volumes)
            mounts[index] = f"{wizard.DATA_ROOT}/{key}:{target}"

    # Bind mounts lack Docker's image-directory ownership initialization.
    owned = {"datasvc-data", "device-enrichment-rules", "log-collector-data", "logs", "trapd-data"}
    paths = {
        parts[0]
        for service in services.values()
        if service.get("user") == "10001:10001"
        for mount in service.get("volumes", [])
        if mount.startswith(wizard.DATA_ROOT + "/")
        for parts in [mount[len(wizard.DATA_ROOT) + 1:].split(":")]
        if parts[0] in owned and (len(parts) < 3 or "ro" not in parts[2].split(","))
    }
    if paths:
        services["storage-init"] = {
            "image": services["config-updater"]["image"],
            "user": "0:0",
            "volumes": [f"{wizard.DATA_ROOT}/{key}:/storage/{key}" for key in sorted(paths)],
            "command": ["sh", "-ec", "chown 10001:10001 /storage/* && chmod 750 /storage/*"],
        }
        for name, service in services.items():
            if name == "storage-init" or service.get("user") != "10001:10001":
                continue
            if any(
                mount.startswith(wizard.DATA_ROOT + "/")
                and mount[len(wizard.DATA_ROOT) + 1:].split(":", 1)[0] in paths
                for mount in service.get("volumes", [])
            ):
                service.setdefault("depends_on", {})["storage-init"] = {
                    "condition": "service_completed_successfully",
                }


def ensure_settings(service, required):
    """Keep a single value for each release setting, including on newer archives."""
    env = service.get("environment", [])
    if not isinstance(env, list):
        raise ValueError("expected an environment list for agent releases")
    retained = []
    for entry in env:
        key, _, value = entry.partition("=")
        if key not in required:
            retained.append(entry)
        elif value != required[key]:
            raise ValueError(f"conflicting agent release setting: {key}")
    service["environment"] = retained + [f"{k}={v}" for k, v in required.items()]


def configure_agent_releases(services):
    """Backfill release verification and mirrored artifact access for existing archives."""
    from python.runfiles import runfiles

    # Use the same public key compiled into the agent, independent of enrollment.
    path = runfiles.Create().Rlocation(os.environ["AGENT_RELEASE_KEY_PATH"])
    lines = (line.strip() for line in Path(path).read_text().splitlines())
    key = next((line for line in lines if line and not line.startswith("#")), "")
    if len(base64.b64decode(key, validate=True)) != 32:
        raise ValueError("invalid agent release public key")
    ensure_settings(services["web-ng"], {"SERVICERADAR_AGENT_RELEASE_PUBLIC_KEY": key})

    gateway = services["agent-gateway"]
    if "cert-data:/etc/serviceradar/certs:ro" not in gateway.get("volumes", []):
        raise ValueError("agent releases require read-only gateway certificates")
    ensure_settings(gateway, {
        "DATASVC_HOST": "datasvc",
        "DATASVC_PORT": "50057",
        "DATASVC_SEC_MODE": "mtls",
        "DATASVC_CERT_DIR": "/etc/serviceradar/certs",
        "DATASVC_CERT_NAME": "gateway",
        "DATASVC_SERVER_NAME": "datasvc.serviceradar",
    })


def require_enrollment_signing(services):
    """Agents outside the project require signed onboarding tokens."""
    web = services["web-ng"]
    bootstrap = services["config-updater"]
    signing = "/etc/serviceradar/onboarding-signing"
    mount = f"onboarding-signing:{signing}"
    setting = "SERVICERADAR_ONBOARDING_TOKEN_PRIVATE_KEY"
    env = web.get("environment", [])
    signing_files = [entry for entry in env if entry.partition("=")[0] == setting + "_FILE"]
    if (signing_files != [f"{setting}_FILE={signing}/seed"]
            or any(entry.partition("=")[0] == setting for entry in env)
            or mount + ":ro" not in web.get("volumes", [])
            or mount not in bootstrap.get("volumes", [])):
        raise ValueError("native and remote agents require a Compose release with persistent enrollment signing")


def remote_address(host, lan_ip):
    label = r"[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?"
    if (not host or not lan_ip or len(host) > 253 or not re.fullmatch(rf"(?:{label}\.)+[a-zA-Z][a-zA-Z0-9-]*[a-zA-Z0-9]", host)
            or len(host.split(".")[-1]) > 63):
        raise ValueError("provide both --agent-host DNS name and --lan-ip NAS IPv4 address")
    address = ipaddress.IPv4Address(lan_ip)
    if not address.is_private or address.is_loopback or address.is_link_local or address.is_reserved or address.is_unspecified:
        raise ValueError("expected a private NAS LAN address")
    return address


def agent_access(services, host, lan_ip, native_agent):
    if host is None and lan_ip is None and not native_agent:
        return
    ports = []
    settings = {"SERVICERADAR_GATEWAY_SERVER_NAME": "agent-gateway.serviceradar"}
    if host is not None or lan_ip is not None:
        address = remote_address(host, lan_ip)
        ports.append(f"{address}:50052:50052")
        settings.update({
            "PHX_HOST": host,
            "PHX_CHECK_ORIGIN": f"https://{host},http://localhost:18080,http://127.0.0.1:18080",
        })
    require_enrollment_signing(services)
    gateway = services["agent-gateway"]
    if native_agent:
        ports.extend(["127.0.0.1:50052:50052", "127.0.0.1:50053:50053"])
        ensure_settings(gateway, {"GATEWAY_GRPC_PORT": "50052"})
        # The port in the release command must match the gateway listener.
        for name in ("agent-gateway", "core-elx", "web-ng"):
            ensure_settings(services[name], {"GATEWAY_ARTIFACT_PORT": "50053"})

    gateway["ports"] = ports
    web = services["web-ng"]
    settings["SERVICERADAR_GATEWAY_ADDR"] = (host or "127.0.0.1") + ":50052"
    env = [v for v in web.get("environment", []) if v.partition("=")[0] not in settings]
    web["environment"] = env + [f"{key}={value}" for key, value in settings.items()]


def project_files(data, version, *, agent_host=None, lan_ip=None,
                  listeners=ingest.Listeners(), native_agent=False, use_portal=False):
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
    if native_agent:
        services.pop("agent", None)
        files.pop("serviceradar/docker/compose/agent.mtls.json", None)
        for name in ("agent-data", "agent-checkers"):
            project["volumes"].pop(name, None)
    for name, service in list(services.items()):
        if name == "trapd":
            if listeners.trap is None:
                del services[name]
                continue
            service.pop("profiles", None)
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
        if native_agent and "agent" in dependencies:
            raise ValueError(f"{name} depends on agent and cannot run in native mode")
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
        for mount in service.get("volumes", []):
            source = mount if isinstance(mount, str) else mount.get("source", "") if isinstance(mount, dict) else ""
            if isinstance(source, str) and "docker.sock" in source:
                raise ValueError(f"{name}: Docker socket mount")
    configure_agent_releases(services)
    if listeners.selected:
        listeners.publish(files, services, lan_ip, agent_host)
    gateway_ip = lan_ip if agent_host is not None or not listeners.selected else None
    agent_access(services, agent_host, gateway_ip, native_agent)
    bind_storage(project)
    if version in {"1.15.1", "1.16.1", "1.16.2"}:
        if not services["web-ng"]["image"].endswith(":v" + version):
            raise ValueError("release version and web image differ")
        install_mdex(files, services["web-ng"])
    wizard.configure_worker(files, services["config-updater"])
    services["caddy"]["ports"] = ["127.0.0.1:18080:80"]
    if use_portal:
        portal_proxy.configure_proxy(services, files)
    files["serviceradar/compose.yaml"] = yaml.safe_dump(project, sort_keys=False).encode()
    return files


def agent_mode_check(
    native_agent,
    *,
    require_existing=False,
    data_expr='"${SYNOPKG_PKGVAR:-/var/packages/ServiceRadar/var}/data"',
):
    """Require an unambiguous, matching agent mode for existing package storage."""
    expected = b"native" if native_agent else b"bundled"
    if native_agent:
        unmarked = b"""    else
        mode_fail "Cannot determine existing ServiceRadar agent mode. Switching modes requires a fresh installation."
"""
        prerequisites = b"""    if [ -L "$data/onboarding-signing" ] || [ ! -d "$data/onboarding-signing" ] ||
       [ -e "$data/agent-data" ] || [ -L "$data/agent-data" ] ||
       [ -e "$data/agent-checkers" ] || [ -L "$data/agent-checkers" ]; then
        mode_fail "Incomplete or conflicting ServiceRadar storage for native agent mode."
    fi
"""
    else:
        unmarked = b""
        prerequisites = b"""    if [ -L "$data/onboarding-signing" ] ||
       [ -L "$data/agent-data" ] || [ ! -d "$data/agent-data" ] ||
       [ -L "$data/agent-checkers" ] || [ ! -d "$data/agent-checkers" ]; then
        mode_fail "Incomplete or invalid ServiceRadar storage for bundled agent mode."
    fi
"""
    missing = b"""else
    mode_fail "Earlier named-volume trials require a fresh install."
""" if require_existing else b""
    return b"""#!/bin/sh
set -eu
mode_fail() {
    printf '%s\\n' "$1" >&2
    if [ -n "${SYNOPKG_TEMP_LOGFILE:-}" ]; then
        printf '%s\\n' "$1" > "$SYNOPKG_TEMP_LOGFILE"
    fi
    exit 1
}
data=""" + data_expr.encode() + b"""
if [ -e "$data" ] || [ -L "$data" ]; then
    if [ -L "$data" ] || [ ! -d "$data" ]; then
        mode_fail "Cannot verify ServiceRadar agent mode for existing storage."
    fi
    marker="$data/.agent-mode"
    if [ -e "$marker" ] || [ -L "$marker" ]; then
        if [ -L "$marker" ] || [ ! -f "$marker" ] || [ ! -r "$marker" ]; then
            mode_fail "Invalid ServiceRadar agent mode marker."
        fi
        mode=""
        size=$(wc -c < "$marker")
        if [ "$((size))" -eq 7 ] || [ "$((size))" -eq 8 ]; then
            {
                if IFS= read -r line && ! IFS= read -r extra && [ -z "$extra" ]; then
                    mode=$line
                fi
            } < "$marker"
            case "$mode" in
                bundled) [ "$((size))" -eq 8 ] || mode="" ;;
                native) [ "$((size))" -eq 7 ] || mode="" ;;
                *) mode="" ;;
            esac
        fi
        if [ -z "$mode" ]; then
            mode_fail "Invalid ServiceRadar agent mode marker."
        fi
        if [ "$mode" != """ + expected + b""" ]; then
            mode_fail "Keep the existing agent mode. Switching modes requires a fresh installation."
        fi
""" + unmarked + b"""    fi
    if [ -L "$data/bootstrap" ] || [ ! -d "$data/bootstrap" ]; then
        mode_fail "Incomplete ServiceRadar storage for existing agent mode."
    fi
""" + prerequisites + missing + b"""fi
"""


def package(source, version, revision, *, agent_host=None, lan_ip=None,
            listeners=ingest.Listeners(), native_agent=False, private_web=False):
    use_portal = not (private_web or native_agent or agent_host or listeners.selected)
    project = project_files(source, version, agent_host=agent_host, lan_ip=lan_ip,
                            listeners=listeners, native_agent=native_agent, use_portal=use_portal)
    services = yaml.safe_load(project["serviceradar/compose.yaml"])["services"]
    web_guard = portal.PORTAL_GUARD if use_portal else portal.PRIVATE_GUARD
    preupgrade_guard = agent_mode_check(native_agent, require_existing=True)
    preinst_guard = agent_mode_check(native_agent)
    postinst_guard = agent_mode_check(native_agent, data_expr='"${SYNOPKG_PKGVAR:?}/data"')
    mode = "native" if native_agent else "bundled"
    payload = gzip.compress(pack(project), mtime=0)
    resource = {"docker-project": {"projects": [{
        "name": "serviceradar",
        "path": "serviceradar",
        "build_params": {"build": False, "force_recreate": True},
    }]}}
    if use_portal:
        resource["webservice"] = portal.webservice()
    info = f'''package="ServiceRadar"
displayname="ServiceRadar"
version="{version}-{revision:04d}"
arch="x86_64"
os_min_ver="7.2.1-69057"
maintainer="Carver Automation"
{portal.WEB_INFO if use_portal else portal.PRIVATE_INFO}startable="yes"
'''
    members = {
        "INFO": info.encode(),
        "PACKAGE_ICON.PNG": Path(__file__).with_name("PACKAGE_ICON.PNG").read_bytes(),
        "PACKAGE_ICON_256.PNG": Path(__file__).with_name("PACKAGE_ICON_256.PNG").read_bytes(),
        "WIZARD_UIFILES/install_uifile": wizard.install_ui(use_portal=use_portal),
        "WIZARD_UIFILES/uninstall_uifile": wizard.uninstall_ui(),
        "scripts/preuninst": wizard.PREUNINST,
        "scripts/preupgrade": preupgrade_guard + web_guard,
        "scripts/preinst": preinst_guard + web_guard
                           + (portal.CHECK_BACKEND if use_portal else b"") + wizard.VALIDATE,
        "scripts/postinst": postinst_guard + web_guard + wizard.postinst(services, mode=mode)
                            + (portal.MARK_PORTAL if use_portal else b""),
        "package.tgz": payload,
        "conf/resource": json.dumps(resource).encode(),
        "conf/privilege": json.dumps({"defaults": {"run-as": "package"}}).encode(),
        "scripts/start-stop-status": STATUS,
    }
    for step in ("postuninst", "postupgrade"):
        members["scripts/" + step] = b"#!/bin/sh\nexit 0\n"
    return pack(members)


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("archive", type=Path)
    parser.add_argument("--revision", type=int, default=1)
    parser.add_argument("--private-web", action="store_true",
                        help="keep web access on loopback without a Web Station portal")
    parser.add_argument("--native-agent", action="store_true",
                        help="use a separately enrolled DSM agent instead of the bundled container on fresh installs")
    parser.add_argument("--agent-host", help="DNS name served by the trusted DSM HTTPS reverse proxy")
    parser.add_argument("--lan-ip", help="NAS LAN IPv4 address for selected listeners or the agent gateway")
    parser.add_argument("--syslog-port", type=int, help="publish syslog on this TCP and UDP port")
    parser.add_argument("--otlp-port", type=int, help="publish OTLP/gRPC with mTLS on this TCP port")
    parser.add_argument("--trap-port", type=int, help="enable trapd and publish this UDP port")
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
    listeners = ingest.Listeners(syslog=args.syslog_port, otlp=args.otlp_port, trap=args.trap_port)
    try:
        content = package(data, version, args.revision, agent_host=args.agent_host,
                          lan_ip=args.lan_ip, listeners=listeners, native_agent=args.native_agent,
                          private_web=args.private_web)
    except ValueError as error:
        parser.error(str(error))
    output.write_bytes(content)
    output.with_suffix(".spk.sha256").write_text(f"{hashlib.sha256(content).hexdigest()}  {output.name}\n")
    print(output)


if __name__ == "__main__":
    main()
