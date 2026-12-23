"""Throwaway: does what the runner of rules_apple does, always with a new simulator, and records it."""

import json
import os
from pathlib import Path
import subprocess
import sys
import time

import experiment as e


def simctl(*args, check=True):
    return subprocess.run(["xcrun", "simctl", *args], capture_output=True, text=True, check=check).stdout


runtimes = [r for r in json.loads(simctl("list", "runtimes", "-j"))["runtimes"] if r["platform"] == "iOS" and r["isAvailable"]]
sdk = os.environ["SIMULATOR_SDK_VERSION"]
runtime = next(r for r in runtimes if r["version"].startswith(sdk))
udid = simctl("create", f"TRACE_{os.getpid()}", os.environ["SIMULATOR_DEVICE_TYPE"], runtime["identifier"]).strip()
e.note(f"start {e.START} created {udid} {runtime['version']}")
with open(os.path.join(e.OUT, "errors.txt"), "w") as errors:
    subprocess.Popen(["python3", "-I", str(Path(__file__).resolve().with_name("record_machine.py")), e.OUT, udid, "1" if e.DEEP else "0"],
                     stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=errors, start_new_session=True)
if e.KIND == "bootjobs":
    subprocess.run(["xcrun", "simctl", "boot", udid, *[f"--disabledJob={j}" for j in e.JOBS]], check=True, stdout=sys.stderr)
    subprocess.run(["xcrun", "simctl", "bootstatus", udid], stdout=sys.stderr)
else:
    subprocess.run(["xcrun", "simctl", "bootstatus", udid, "-b"], stdout=sys.stderr)
e.note("booted")
time.sleep(3)
print(udid)
