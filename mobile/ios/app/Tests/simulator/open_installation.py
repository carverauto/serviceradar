"""Starts the stub server and prepares the simulator for it. Runs before the UI tests."""

import os
from pathlib import Path
import subprocess

import installation
import settled

# Services that start by themselves in a new simulator, keep the Mac busy and serve no test.
NOT_NEEDED = (
    # Push notifications. It calls Apple many times a second and never gets through. Each call
    # needs a certificate check, and then the checks of the app have to wait.
    "com.apple.apsd",
    # The widgets of the Home Screen.
    "com.apple.chronod",
    # Shortcuts.
    "com.apple.siriactionsd",
    # Messages of the App Store.
    "com.apple.amsengagementd",
    # They look for faces and things in the sample photos, at times with the whole processor.
    "com.apple.photoanalysisd",
    "com.apple.mediaanalysisd",
)
# ESRCH, as launchctl gives it back.
NOT_RUNNING = 3
# A new simulator leaves no idle time at all. On GitHub 15 percent is as good as it gets for long.
IDLE = settled.Idle(percent=15, seconds=10)
SECONDS_TO_SETTLE = 120


def stop(service: str) -> None:
    launchctl = ("xcrun", "simctl", "spawn", os.environ["SIMULATOR_UDID"], "launchctl")
    name = f"user/foreground/{service}"
    subprocess.run([*launchctl, "disable", name], check=True)
    stopped = subprocess.run([*launchctl, "bootout", name]).returncode
    # It does not run in a simulator that had tests before.
    if stopped not in (0, NOT_RUNNING):
        raise SystemExit(f"cannot stop {name}: {stopped}")


# First of all, because the rest is slow while they run.
for service in NOT_NEEDED:
    stop(service)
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

waited = settled.wait_until_settled(IDLE, SECONDS_TO_SETTLE)
if waited is None:
    # The tests can still pass, and they have a second try.
    print(f"The Mac is still busy after {SECONDS_TO_SETTLE} seconds. The first test can be slow or lose a tap.")
else:
    print(f"The Mac has settled after {waited} seconds.")
