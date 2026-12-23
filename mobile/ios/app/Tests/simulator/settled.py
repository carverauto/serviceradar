"""Tells when the Mac has done the work that a new simulator makes, so that the tests do not start in it."""

from collections.abc import Iterable, Iterator
import subprocess


def seconds_until_settled(idle: Iterable[int], at_least: int, in_a_row: int) -> int | None:
    """After how many readings the last ones were all high enough, or None if that never happens."""
    row = 0
    for count, reading in enumerate(idle, start=1):
        row = row + 1 if reading >= at_least else 0
        if row == in_a_row:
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


def wait_until_settled(at_least: int, in_a_row: int, limit: int) -> int | None:
    """Reads the idle time once a second, for limit seconds at most."""
    command = ["iostat", "-n", "0", "-w", "1", "-c", str(limit + 1)]
    with subprocess.Popen(command, stdout=subprocess.PIPE, text=True) as iostat:
        try:
            return seconds_until_settled(idle_readings(iostat.stdout), at_least, in_a_row)
        finally:
            iostat.terminate()
