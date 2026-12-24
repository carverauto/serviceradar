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

# What starts by itself in a new simulator, keeps the processor busy and serves no test.
NOT_NEEDED = (
    "com.apple.chronod",  # the widgets on the Home Screen
    "com.apple.siriactionsd",  # shortcuts
    "com.apple.amsengagementd",  # messages of the App Store
    "com.apple.photoanalysisd",
    "com.apple.mediaanalysisd",  # looks for faces and things in the sample photos
)
e.note("prepare")
if e.KIND != "unchanged":
    launch = ("xcrun", "simctl", "spawn", os.environ["SIMULATOR_UDID"], "launchctl")
    for service in NOT_NEEDED:
        results = [subprocess.run([*launch, action, "user/foreground/" + service], capture_output=True, text=True) for action in ("disable", "bootout")]
        e.note(f"off {service} {[(r.returncode, r.stderr.strip()[:60]) for r in results]}")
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
if e.KIND == "off-wait":
    e.note(f"settled after {settled.wait_until_settled(average=15, over=10, limit=120)}")
e.note("tests may start")
