"""Starts the stub server and prepares the simulator for it. Runs before the UI tests."""

import os
from pathlib import Path
import subprocess

import installation

directory = Path(os.environ["TEST_TMPDIR"]) / "installation"
installation.make_certificates(directory)
appearance = "dark" if os.environ["TEST_TARGET"].endswith(":dark_ui_tests") else "light"
for command in (
    ("keychain", os.environ["SIMULATOR_UDID"], "add-root-cert", str(installation.authority(directory))),
    # XCTest has a setting for it too, but the app stayed light with it.
    ("ui", os.environ["SIMULATOR_UDID"], "appearance", appearance),
):
    subprocess.run(["xcrun", "simctl", *command], check=True)
process, _ = installation.start(directory, Path(os.environ["TEST_UNDECLARED_OUTPUTS_DIR"]) / "stub_server.log")
(directory / "pid").write_text(str(process.pid))
