"""Points over time: the metrics of a story, and the counters of the interfaces of every device."""

from collections.abc import Callable
from datetime import datetime, timedelta

import explore_rows as rows
import srql
import story_ports

ENTITY = "timeseries_metrics"
# A counter of a port. Everything else is a value of the device.
_COUNTERS = {"ifHCInOctets", "ifHCOutOctets", "ifInOctets", "ifOutOctets", "ifInErrors", "ifOutErrors"}


def answer(
    query: srql.Query, value: Callable | None, interfaces: list[dict], now: datetime, limit: int, start: int
) -> tuple[list[dict], str | None]:
    """As the real server: always the oldest point first. `sort:timestamp:desc` keeps the newest ones when there
    are more than the limit, and the others are on the next page."""
    buckets, names = query.values("bucket"), query.values("metric_name")
    if not buckets or not names:
        raise srql.invalid(f"{ENTITY} needs bucket and metric_name")
    period = query.period or srql.Period(now - timedelta(hours=24), now)
    step = srql.length(buckets[0])
    devices = query.values("device_id")
    if devices and _COUNTERS & {*names}:
        found = _rates(query, names, interfaces, period, step)
    elif value is None:
        found = _points(query, names, period, step)
    else:
        found = _values(devices, value, names, period, step)
    found.sort(key=lambda point: (point["timestamp"], point["series"]))
    left = max(len(found) - start, 0)
    kept = found[max(left - limit, 0) : left] if ("timestamp", True) in query.sort else found[start : start + limit]
    return kept, str(start + limit) if left > limit else None


def _rates(query: srql.Query, names: list[str], interfaces: list[dict], period: srql.Period, step: timedelta):
    """`series:if_index` has a line for each port, which is the mean of its counters."""
    ports, devices = query.values("if_index"), query.values("device_id")
    asked = [
        port for port in interfaces if port["device_id"] in devices and (not ports or str(port["if_index"]) in ports)
    ]
    by_port = query.values("series") == ["if_index"]
    times = rows.times(period.start, period.end, step)
    found = []
    for port in asked:
        for time in times:
            values = {name: story_ports.rate(port, name, time) for name in names if name in _COUNTERS}
            known = {name: rate for name, rate in values.items() if rate is not None}
            if by_port and known:
                known = {str(port["if_index"]): sum(known.values()) / len(known)}
            found += [{"timestamp": rows.written(time), "series": name, "value": rate} for name, rate in known.items()]
    return found


def _points(query: srql.Query, names: list[str], period: srql.Period, step: timedelta) -> list[dict]:
    """The agent of the first host measures it."""
    is_counter = bool(query.values("if_index"))
    if not is_counter and query.values("device_id") not in ([], [rows.device_uid(1)]):
        return []
    return [
        point
        for name in names
        if name in rows.SERIES and name.startswith("if") == is_counter
        for point in rows.series(name, period.start, period.end, step)
    ]


def _values(devices: list[str], value: Callable, names: list[str], period: srql.Period, step: timedelta) -> list[dict]:
    """Those of a story, for each device that is asked for."""
    return [
        {"timestamp": rows.written(time), "series": name, "value": found}
        for name in names
        for uid in devices
        for time in rows.times(period.start, period.end, step)
        if (found := value(uid, name, time)) is not None
    ]
