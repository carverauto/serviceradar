"""Read the DSM INFO format independently from the SPK builder."""

import re


def parse_info(raw):
    info = {}
    for line in raw.decode().splitlines():
        match = re.fullmatch(r'([A-Za-z_][A-Za-z0-9_]*)="([^"\\]*)"', line)
        if not match:
            raise AssertionError(f"invalid INFO line: {line!r}")
        key, value = match.groups()
        if key in info:
            raise AssertionError(f"duplicate INFO key: {key}")
        info[key] = value
    return info
