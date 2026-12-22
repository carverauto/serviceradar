"""Stops the stub server that open_installation.py started, and the simulator. Runs after the UI tests."""

import os
from pathlib import Path
import signal
import subprocess

pid = Path(os.environ["TEST_TMPDIR"]) / "installation" / "pid"
os.kill(int(pid.read_text()), signal.SIGTERM)
# Two simulators at once are too much for a runner of GitHub.
subprocess.run(["xcrun", "simctl", "shutdown", os.environ["SIMULATOR_UDID"]], check=True)
