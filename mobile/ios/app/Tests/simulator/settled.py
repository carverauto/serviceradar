"""Tells when the Mac is done with the work that a new simulator makes, so that no test starts in the middle of it."""

from collections import deque
from collections.abc import Iterable, Iterator
from dataclasses import dataclass
import subprocess


@dataclass(frozen=True)
class Idle:
    """The processor has to be idle for this share of the time, on average over so many seconds."""

    percent: int
    seconds: int


def seconds_until(idle: Idle, readings: Iterable[int]) -> int | None:
    """Takes one reading for each second. None if the last one comes too early."""
    latest = deque(maxlen=idle.seconds)
    for count, reading in enumerate(readings, start=1):
        latest.append(reading)
        if len(latest) == idle.seconds and sum(latest) >= idle.percent * idle.seconds:
            return count
    return None


def idle_readings(iostat: Iterable[str]) -> Iterator[int]:
    """The idle time in percent, from what iostat prints when it shows no disk."""
    # Columns of three characters, and no space between them: user, system, idle.
    rows = (line for line in iostat if line[6:9].strip().isdigit())
    # The first row is the average since the Mac started.
    next(rows, None)
    for row in rows:
        yield int(row[6:9])


def wait_until_settled(idle: Idle, limit: int) -> int | None:
    """Gives back how many seconds it took, or None if the limit was reached."""
    # A test of Bazel does not have /usr/sbin on its path.
    command = ["/usr/sbin/iostat", "-n", "0", "-w", "1", "-c", str(limit + 1)]
    with subprocess.Popen(command, stdout=subprocess.PIPE, text=True) as iostat:
        try:
            return seconds_until(idle, idle_readings(iostat.stdout))
        finally:
            iostat.terminate()
