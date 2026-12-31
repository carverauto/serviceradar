"""Build the default DSM evaluation package from declared release inputs."""

import re
import sys
from pathlib import Path

from build.packaging.synology import spk


def main(version_file, archive, output):
    version = version_file.read_text().strip()
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        raise ValueError("DSM packages require a stable release version")
    output.write_bytes(spk.package(archive.read_bytes(), version, 1))


if __name__ == "__main__":
    main(*map(Path, sys.argv[1:]))
