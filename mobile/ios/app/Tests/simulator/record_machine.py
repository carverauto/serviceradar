"""Throwaway: idle time every 2 s, processor time by program every 10 s, a picture every 30 s."""

import collections
import datetime
import os
import subprocess
import sys
import threading
import time

out, udid, deep = sys.argv[1], sys.argv[2], sys.argv[3] == "1"
STOP = os.path.join(out, "stop")
end = time.time() + 30 * 60


def now():
    return f"{datetime.datetime.now(datetime.timezone.utc):%H:%M:%S}"


def going():
    return time.time() < end and not os.path.exists(STOP)


def idle():
    with subprocess.Popen(["/usr/sbin/iostat", "-n", "0", "-w", "1"], stdout=subprocess.PIPE, text=True) as p, open(out + "/idle.txt", "w") as f:
        for line in p.stdout:
            if line[6:9].strip().isdigit():
                f.write(f"{now()} {line.rstrip()}\n")
                f.flush()
            if not going():
                p.terminate()


def seconds(t):
    m, s = t.rsplit(":", 1)
    h = 0
    if ":" in m:
        h, m = m.split(":")
    return int(h) * 3600 + int(m) * 60 + float(s)


def programs():
    before, last = {}, time.time()
    while going():
        time.sleep(10)
        r = subprocess.run(["ps", "-axo", "pid=,ppid=,time=,comm="], capture_output=True, text=True).stdout
        t = time.time()
        used, new, after = collections.Counter(), collections.Counter(), {}
        for line in r.splitlines():
            pid, ppid, cpu, name = line.split(None, 3)
            name = ("sim:" if "RuntimeRoot" in name or "/Devices/" in name else "") + os.path.basename(name)
            after[pid] = (seconds(cpu), name)
            used[name] += after[pid][0] - before.get(pid, (0,))[0]
            if pid not in before:
                new[name] += 1
        highest = max((int(p) for p in after), default=0)
        with open(out + "/programs.txt", "a") as f:
            f.write(f"=== {now()} over {t - last:.1f}s alive {len(after)} highest pid {highest} known {100 * sum(used.values()) / (t - last):.0f}%\n")
            f.write("cpu " + ", ".join(f"{n} {100 * v / (t - last):.0f}" for n, v in used.most_common(30) if v > 0.05) + "\n")
            f.write("new " + ", ".join(f"{n} {v}" for n, v in new.most_common(30)) + "\n")
        before, last = after, t


def pictures():
    while going():
        time.sleep(60)
        try:
            subprocess.run(["xcrun", "simctl", "io", udid, "screenshot", "--type=jpeg", f"{out}/{now().replace(':', '')}.jpg"],
                           capture_output=True, timeout=25)
        except subprocess.TimeoutExpired:
            pass


def execs():
    """Every program that starts, for 6 s of each minute."""
    while going():
        with open(out + "/execs.txt", "a") as f:
            f.write(f"=== {now()}\n")
            f.flush()
            subprocess.run(["sudo", "-n", "fs_usage", "-w", "-f", "exec", "-t", "6"], stdout=f, stderr=f)
        time.sleep(54)


threads = [threading.Thread(target=t) for t in [idle, programs, pictures] + ([execs] if deep else [])]
for t in threads:
    t.start()
