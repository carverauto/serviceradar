"""Stops the stub server that open_installation.py started, and the simulator. Runs after the UI tests."""

import os
from pathlib import Path
import re
import signal
import subprocess

SIMULATOR = os.environ["SIMULATOR_UDID"]
# How far each request of a program on the simulator got, and what the service that judges certificates did.
NETWORK = 'subsystem == "com.apple.CFNetwork" OR process == "trustd"'


def save_network_log(log: Path) -> None:
    """The tests have their result by now, so a simulator that does not answer only costs the log."""
    show = ("log", "show", "--last", "90m", "--style", "compact", "--predicate", NETWORK)
    try:
        output = subprocess.run(["xcrun", "simctl", "spawn", SIMULATOR, *show], capture_output=True, timeout=180)
    except subprocess.TimeoutExpired:
        print("the simulator did not give its network log in time")
        return
    if output.returncode:
        print("the simulator gave no network log:", output.stderr.decode(errors="replace"))
    # The parameters of an address can hold secrets.
    log.write_bytes(re.sub(rb"\?[^\s,>\"]+", b"?...", output.stdout))


pid = Path(os.environ["TEST_TMPDIR"]) / "installation" / "pid"
os.kill(int(pid.read_text()), signal.SIGTERM)
save_network_log(Path(os.environ["TEST_UNDECLARED_OUTPUTS_DIR"]) / "simulator_network.log")
# Two simulators at once are too much for a runner of GitHub.
subprocess.run(["xcrun", "simctl", "shutdown", SIMULATOR], check=True)
