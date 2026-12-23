"""Starts the stub server and prepares the simulator for it. Runs before the UI tests."""

import os
from pathlib import Path
import subprocess

import installation

# The service for push notifications.
PUSH = "user/foreground/com.apple.apsd"
# What launchctl bootout returns for a service that is not loaded.
NOT_RUNNING = (3, 113)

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
launchctl = ["xcrun", "simctl", "spawn", os.environ["SIMULATOR_UDID"], "launchctl"]
subprocess.run([*launchctl, "disable", PUSH], check=True)
# A simulator that ran the tests before still has it disabled, so it is not running.
stopped = subprocess.run([*launchctl, "bootout", PUSH], check=False)
if stopped.returncode not in (0, *NOT_RUNNING):
    raise subprocess.CalledProcessError(stopped.returncode, stopped.args)
process, _ = installation.start(directory, Path(os.environ["TEST_UNDECLARED_OUTPUTS_DIR"]) / "stub_server.log")
(directory / "pid").write_text(str(process.pid))
