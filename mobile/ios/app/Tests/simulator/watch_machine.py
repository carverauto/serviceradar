"""Throwaway: writes down every ten seconds what the Mac is busy with while a UI test runs."""

import datetime
import os
from pathlib import Path
import re
import subprocess
import sys
import time

out = Path(sys.argv[1])
udid = sys.argv[2]
out.mkdir(parents=True, exist_ok=True)
WATCHED = ("trustd", "ServiceRadar", "looks_ui_tests-Runner", "nsurlsessiond", "networkd", "mDNSResponder", "securityd")
sampled = {}


def run(*command, limit=25):
    try:
        return subprocess.run(command, capture_output=True, text=True, timeout=limit).stdout
    except subprocess.TimeoutExpired:
        return "timed out\n"


def probe():
    """How long the stub server needs to answer the Mac itself."""
    return run("curl", "-sk", "-o", "/dev/null", "-m", "20", "-w", "%{http_code} %{time_appconnect} %{time_total}",
               "https://localhost:8443/_stub/requests")


end = time.time() + 45 * 60
while time.time() < end:
    now = datetime.datetime.now(datetime.timezone.utc).strftime("%H:%M:%S")
    top = run("top", "-l", "2", "-s", "2", "-n", "22", "-o", "cpu", "-stats", "pid,command,cpu,mem,threads,state")
    last = top[top.rfind("Processes:"):]
    with open(out / "top.txt", "a") as f:
        f.write(f"=== {now} stub {probe()}\n{last}\n")
    for line in run("ps", "-axo", "pid=,%cpu=,comm=").splitlines():
        pid, cpu, name = line.split(None, 2)
        name = os.path.basename(name)
        if name in WATCHED and udid and (float(cpu) > 60 or name == "ServiceRadar") and sampled.get(name, 0) < 25:
            sampled[name] = sampled.get(name, 0) + 1
            text = run("sample", pid, "1", "-mayDie")
            (out / f"sample-{name}-{now.replace(':', '')}-{re.sub('[^0-9]', '', cpu)}.txt").write_text(text[:400_000])
    time.sleep(6)
