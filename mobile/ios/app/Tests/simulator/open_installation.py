"""Starts the stub server and prepares the simulator for it. Runs before the UI tests."""

import os
from pathlib import Path
import subprocess

import installation

# The service for push notifications.
PUSH = "user/foreground/com.apple.apsd"
# ESRCH, as launchctl gives it back.
NOT_RUNNING = 3

directory = Path(os.environ["TEST_TMPDIR"]) / "installation"
installation.make_certificates(directory)
appearance = "dark" if os.environ["TEST_TARGET"].endswith(":dark_ui_tests") else "light"
for command in (
    ("keychain", os.environ["SIMULATOR_UDID"], "add-root-cert", str(installation.authority(directory))),
    # XCTest has a setting for it too, but the app stayed light with it.
    ("ui", os.environ["SIMULATOR_UDID"], "appearance", appearance),
):
    subprocess.run(["xcrun", "simctl", *command], check=True)
# In a new simulator it calls Apple many times a second and never gets through. Each call needs a
# certificate check, and then the checks of the app have to wait.
launchctl = ("xcrun", "simctl", "spawn", os.environ["SIMULATOR_UDID"], "launchctl")
subprocess.run([*launchctl, "disable", PUSH], check=True)
stopped = subprocess.run([*launchctl, "bootout", PUSH]).returncode
# It does not run in a simulator that had tests before.
if stopped not in (0, NOT_RUNNING):
    raise SystemExit(f"cannot stop {PUSH}: {stopped}")
process, _ = installation.start(directory, Path(os.environ["TEST_UNDECLARED_OUTPUTS_DIR"]) / "stub_server.log")
(directory / "pid").write_text(str(process.pid))
