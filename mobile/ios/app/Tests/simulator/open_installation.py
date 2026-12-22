"""Starts the stub server and makes the simulator trust it. Runs before the UI tests."""

import os
from pathlib import Path
import subprocess

import installation

directory = Path(os.environ["TEST_TMPDIR"]) / "installation"
installation.make_certificates(directory)
subprocess.run(
    [
        *("xcrun", "simctl", "keychain", os.environ["SIMULATOR_UDID"]),
        *("add-root-cert", str(installation.authority(directory))),
    ],
    check=True,
)
process, _ = installation.start(directory, Path(os.environ["TEST_UNDECLARED_OUTPUTS_DIR"]) / "stub_server.log")
(directory / "pid").write_text(str(process.pid))
