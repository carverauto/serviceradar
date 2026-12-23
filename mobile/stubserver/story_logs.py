"""What the devices of a story logged in its last hour."""

from collections.abc import Callable

from story_devices import NOW, START, Device

# Errors in each minute from 01:32 to 02:31, most of them since the outage began.
ERRORS = [0, 0, 1, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 1, 0, 0]
ERRORS += [0] * 11 + [1, 12, 9, 7, 5, 4, 3, 2, 2, 2, 1, 2, 1, 2, 1, 1, 1, 1, 1]
_LEVELS = {"ERROR": 17, "WARN": 13, "INFO": 9}
# What the devices of the outage wrote about themselves before they stopped, and what their neighbour saw.
_OUTAGE = (
    (START, 21, "ERROR", "edge-rtr-01", "Interface ge-0/0/1 changed state to down"),
    (START, 3, "ERROR", "ups-02", "Output switched off: battery empty"),
    (START - 2, 40, "WARN", "ups-02", "Battery low, 2 min left"),
    (START - 3, 12, "WARN", "core-sw-01", "Power supply 2 has no input"),
    (112, 8, "WARN", "ups-02", "Input power lost, on battery"),
)
_NEIGHBOUR = ("No answer from the neighbour on ge-0/0/1", "Route withdrawn: next hop cannot be reached")


def logs(devices: list[Device], told: int, at: Callable[[int], str]) -> list[dict]:
    by_name = {device.name: device for device in devices}
    online = [device for device in devices if device.state == "available"][:40]
    lines = []
    if by_name.get("core-sw-01") and by_name["core-sw-01"].offline == START:
        lines += [(minute, second, level, by_name[name], text) for minute, second, level, name, text in _OUTAGE]
        router = by_name["edge-rtr-01"]
        for before, count in enumerate(reversed(ERRORS)):
            for n in range(count):
                lines.append((NOW - before, 59 - n, "ERROR", router, _NEIGHBOUR[n % 2]))
    for n in range(180 if online else 0):
        device = online[n % len(online)]
        lines.append((told - n // 3, 45 - 15 * (n % 3), "INFO", device, "Configuration saved" if n % 7 else "Login"))
    # Seconds only bring them into an order, and none is later than now.
    lines = [line for line in lines if line[0] < told or line[1] == 0]
    lines.sort(key=lambda line: line[:2], reverse=True)
    return [_log(number, *line, at) for number, line in enumerate(lines, 1)]


def _log(number: int, minute: int, second: int, level: str, device: Device, text: str, at) -> dict:
    return {
        "id": f"00000000-0000-4000-8000-7{number:011}",
        "timestamp": f"{at(minute)[:-3]}{second:02}Z",
        "body": text,
        "severity_text": level,
        "severity_number": _LEVELS[level],
        "service_name": None,
        "service_version": None,
        "source": device.host,
        "source_ip": device.ip,
        "scope_name": None,
        "attributes": None,
        "resource_attributes": f'{{"host.name":"{device.host}"}}',
        "trace_id": None,
        "span_id": None,
        "_device": device.uid,
    }
