"""Tells when the Mac has done the work that a new simulator makes, so that the tests do not start in it."""

from collections import deque
from collections.abc import Iterable, Iterator
import subprocess


def seconds_until_settled(idle: Iterable[int], average: int, over: int) -> int | None:
    """After how many readings the last ones, over in number, reach the average, or None if they never do."""
    latest = deque(maxlen=over)
    for count, reading in enumerate(idle, start=1):
        latest.append(reading)
        if len(latest) == over and sum(latest) >= average * over:
            return count
    return None


def idle_readings(iostat: Iterable[str]) -> Iterator[int]:
    """The idle time of the processor in percent, from what iostat prints without any disk."""
    # Columns of three characters without a space between them: user, system, idle.
    rows = (line for line in iostat if line[6:9].strip().isdigit())
    # The first row is the average since the Mac started.
    next(rows, None)
    for row in rows:
        yield int(row[6:9])


def wait_until_settled(average: int, over: int, limit: int) -> int | None:
    """Reads the idle time once a second, for limit seconds at most."""
    # A test of Bazel does not have /usr/sbin on its path.
    command = ["/usr/sbin/iostat", "-n", "0", "-w", "1", "-c", str(limit + 1)]
    with subprocess.Popen(command, stdout=subprocess.PIPE, text=True) as iostat:
        try:
            return seconds_until_settled(idle_readings(iostat.stdout), average, over)
        finally:
            iostat.terminate()
