"""Throwaway: which start this run uses. START is unchanged, settle, bootout or bootjobs; +deep records more."""

import os

START = os.environ.get("START", "unchanged")
KIND = START.split("+")[0]
DEEP = START.endswith("+deep")
OUT = os.path.join(os.environ["TEST_UNDECLARED_OUTPUTS_DIR"], "machine")
os.makedirs(OUT, exist_ok=True)
JOBS = ["com.apple.chronod", "com.apple.apsd"]


def note(text):
    import datetime
    with open(os.path.join(OUT, "events.txt"), "a") as f:
        f.write(f"{datetime.datetime.now(datetime.timezone.utc):%H:%M:%S} {text}\n")
