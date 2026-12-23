"""Throwaway version: keeps what the simulator did, then deletes it."""

import os
from pathlib import Path
import signal
import subprocess

import experiment as e

SIMULATOR = os.environ["SIMULATOR_UDID"]
e.note("tests done")
os.kill(int((Path(os.environ["TEST_TMPDIR"]) / "installation" / "pid").read_text()), signal.SIGTERM)
Path(e.OUT, "stop").touch()


def keep(name, *command, limit=60):
    with open(os.path.join(e.OUT, name), "w") as f:
        try:
            subprocess.run(command, stdout=f, stderr=f, timeout=limit)
        except subprocess.TimeoutExpired:
            f.write("timed out")


keep("services_after.txt", "xcrun", "simctl", "spawn", SIMULATOR, "launchctl", "list")
keep("crashes.txt", "sh", "-c", "ls -lT ~/Library/Logs/DiagnosticReports /Library/Logs/DiagnosticReports; csrutil status")
if e.DEEP:
    keep("daemons.txt", "sh", "-c", "find /Library/Developer/CoreSimulator/Volumes -path '*RuntimeRoot/System/Library/LaunchDaemons/*'")
    keep("launchd.txt", "sh", "-c", "log show --last 14m --info --style compact --predicate 'process == \"launchd_sim\"' | head -c 12000000", limit=180)
    keep("crash_samples.txt", "sh", "-c", "cd ~/Library/Logs/DiagnosticReports && for f in $(ls -t | head -40); do echo \"== $f\"; head -c 3000 \"$f\"; done")
subprocess.run(["xcrun", "simctl", "delete", SIMULATOR], check=True)
e.note("deleted")
