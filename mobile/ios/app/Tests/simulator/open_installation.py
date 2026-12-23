"""Starts the stub server and prepares the simulator for it. Runs before the UI tests."""

import os
from pathlib import Path
import subprocess

import experiment as e
import installation
import settled

# The service for push notifications.
PUSH = "user/foreground/com.apple.apsd"
# ESRCH, as launchctl gives it back.
NOT_RUNNING = 3

e.note("prepare")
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

if e.KIND == "quiet":
    for action in ("disable", "bootout"):
        done = subprocess.run([*launchctl, action, "user/foreground/com.apple.chronod"], capture_output=True, text=True)
        e.note(f"{action} chronod {done.returncode} {done.stderr.strip()}")
if e.KIND in ("wait", "quiet"):
    e.note(f"settled after {settled.wait_until_settled(average=40, over=10, limit=120)}")
if e.DEEP:
    for name, command in {
        "help.txt": ["xcrun", "simctl", "help", "boot"],
        "services_before.txt": [*launchctl, "list"],
        "foreground.txt": [*launchctl, "print", "user/foreground"],
        "system.txt": [*launchctl, "print", "system"],
    }.items():
        with open(os.path.join(e.OUT, name), "w") as f:
            subprocess.run(command, stdout=f, stderr=f)
e.note("tests may start")
