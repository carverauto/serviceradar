"""Stops the stub server that open_installation.py started. Runs after the UI tests."""

import os
from pathlib import Path
import signal

pid = Path(os.environ["TEST_TMPDIR"]) / "installation" / "pid"
os.kill(int(pid.read_text()), signal.SIGTERM)
