"""Build the downloadable Compose project from declared Bazel inputs."""

import gzip
import io
import re
import sys
import tarfile
from pathlib import Path

import yaml

WRITABLE_DIRECTORIES = ("logs", "docker/compose/rules/device-enrichment")
DIRECTORIES = (*WRITABLE_DIRECTORIES, "docker/compose/creds")
SETTINGS = """# Copy to .env on first install only.
SERVICERADAR_HOST=localhost
SERVICERADAR_HTTP_PORT=18080
SERVICERADAR_HTTPS_PORT=18443
SERVICERADAR_SYSLOG_PORT=1514
"""


def project_files(root):
    version = (root / "VERSION").read_text().strip()
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+(?:-[\w.-]+)?", version):
        raise ValueError(f"invalid release version {version!r}")
    project = yaml.safe_load((root / "docker-compose.yml").read_bytes())
    project["name"] = "serviceradar"
    files = {
        "README.md": (root / "docker/compose/self-hosted.md").read_bytes(),
        ".env.example": SETTINGS.encode(),
    }
    for name, service in project["services"].items():
        service.pop("build", None)
        image = service["image"]
        for variable in ("APP_TAG", "ARANCINI_TAG"):
            image = image.replace("${" + variable + ":-latest}", "v" + version)
        if "latest" in image or ":" not in image.rsplit("/", 1)[-1]:
            raise ValueError(f"{name}: expected a pinned image, got {image}")
        service["image"] = image
        for mount in service.get("volumes", []):
            if isinstance(mount, dict):
                if mount["type"] != "volume":
                    raise ValueError(f"{name}: unsupported mount {mount}")
                continue
            source = re.sub(r"^\$\{\w+:-([^}]+)\}", r"\1", mount).split(":")[0]
            if source in project["volumes"] or source == "/var/run/docker.sock":
                continue
            if source.removeprefix("./") in DIRECTORIES:
                continue
            if not re.fullmatch(r"\./docker/compose/[\w.-]+", source) or source.endswith("/.."):
                raise ValueError(f"{name}: unexpected bind source {source}")
            files[source[2:]] = (root / source).read_bytes()
        for env in service.get("env_file", []):
            if env != "./docker/compose/profiles/${SERVICERADAR_NATS_PROFILE:-small}.env":
                raise ValueError(f"{name}: unexpected environment file {env}")
            for profile in ("small", "medium", "large"):
                path = f"docker/compose/profiles/{profile}.env"
                files[path] = (root / path).read_bytes()
    files["docker-compose.yml"] = yaml.safe_dump(project, sort_keys=False).encode()
    return files


def build(root, output):
    files = project_files(root)
    with gzip.GzipFile(filename="", fileobj=output, mode="wb", mtime=0) as stream:
        with tarfile.open(fileobj=stream, mode="w") as archive:
            for path in sorted([*files, *DIRECTORIES]):
                member = tarfile.TarInfo("serviceradar/" + path)
                if path in DIRECTORIES:
                    member.type = tarfile.DIRTYPE
                    member.mode = 0o755
                    # Unlike named volumes, bind mounts keep the host directory owner.
                    if path in WRITABLE_DIRECTORIES:
                        member.uid = member.gid = 10001
                        member.mode = 0o750
                    archive.addfile(member)
                else:
                    member.size = len(files[path])
                    member.mode = 0o755 if path.endswith(".sh") else 0o644
                    archive.addfile(member, io.BytesIO(files[path]))


if __name__ == "__main__":
    with open(sys.argv[1], "wb") as destination:
        build(Path("."), destination)
