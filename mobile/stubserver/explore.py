"""Answers the queries of the lists, the detail screens and the editor, and changes alerts.

A page has at most PAGE rows, fewer than the apps ask for, so that a test gets to the next page soon.
A query with a `limit:` of its own gets that many. Everything a query cannot do is refused with the text
that the real server would give.
"""

from collections import Counter
from collections.abc import Callable
from dataclasses import dataclass, field, replace
from datetime import datetime, timedelta, timezone

from errors import BadRequest, NotFound, Rejected
import explore_rows as rows
import srql
import story

PAGE = 20
MOST = 500
# Groups that a count has without a limit of its own.
GROUPS = 20
# Who changes the alerts, as in bootstrap.json.
USER = "operator@example.com"
OPEN = ("pending", "escalated")
# Columns of an alert that only a query has, not the answer to an action.
NOT_ANSWERED = {"escalation_level", "last_notification_at", "notification_count"}
SNOOZE = {"15m", "1h", "4h", "24h"}
# Points over time are made for each query.
SERIES = "timeseries_metrics"
CAMERAS = "camera_sources"
CONTROLS = ["agg:", "bucket:", "limit:", "series:", "sort:", "stats:", "time:"]


@dataclass(frozen=True)
class Table:
    rows: list[dict]
    # The column that `time:` is about.
    time: str
    # Filters with another name than their columns. One of the columns has to match.
    filters: dict[str, tuple[str, ...]] = field(default_factory=dict)
    values: dict[str, list[str]] = field(default_factory=dict)
    # The server gives these rows as one document.
    is_document: bool = False
    # The same for each group of a count.
    counts_are_documents: bool = False
    # `tags.site:Porto` filters and counts by a tag.
    has_tags: bool = False
    # The columns while there are no rows.
    shape: tuple[str, ...] = ()

    @property
    def columns(self) -> list[str]:
        return [name for name in (self.rows[0] if self.rows else self.shape) if not name.startswith("_")]

    def columns_of(self, key: str) -> tuple[str, ...] | None:
        # A device may have any tag, so its name cannot be wrong.
        is_known = key in self.columns or (key.startswith("tags.") and self.has_tags)
        return self.filters.get(key) or ((key,) if is_known else None)


class Explore:
    def __init__(self, clock: Callable[[], datetime] = lambda: datetime.now(timezone.utc), name: str = story.DEFAULT):
        self._clock = clock
        # Without it an installation has no flows.
        self.has_starrocks = False
        now = clock()
        self._tables = {
            "devices": Table(
                rows.devices(now),
                "last_seen_time",
                {
                    "availability": ("availability_state",),
                    "last_seen": ("last_seen_time",),
                    "type": ("device_type",),
                },
                {"availability": ["available", "unavailable", "unknown"]},
                counts_are_documents=True,
                has_tags=True,
            ),
            "alerts": Table(
                rows.alerts(now),
                "triggered_at",
                values={
                    "severity": ["critical", "info", "warning"],
                    "status": ["acknowledged", "escalated", "pending", "resolved"],
                },
                counts_are_documents=True,
            ),
            "logs": Table(
                rows.logs(now),
                "timestamp",
                {"severity": ("severity_text",), "device_id": ("_device",)},
                {"severity": ["error", "info", "warn"]},
            ),
            "events": Table(
                rows.events(now),
                "time",
                {"device_uid": ("_uid", "_host", "_ip")},
                {"severity": ["High", "Informational", "Medium"]},
            ),
            "flows": Table(
                rows.flows(now),
                "time",
                {
                    "cidr": ("src_endpoint_ip", "dst_endpoint_ip"),
                    "device_id": ("device_uid",),
                    "direction": ("direction_label",),
                    "ip": ("src_endpoint_ip", "dst_endpoint_ip"),
                },
                {"direction": ["inbound", "internal", "outbound"], "protocol_group": ["tcp", "udp"]},
            ),
            "otel_trace_summaries": Table(rows.traces(now), "timestamp", {"service_name": ("root_service_name",)}),
            "otel_traces": Table(rows.spans(now), "timestamp"),
            "otel_metrics": Table(rows.metrics(now), "timestamp"),
            "interfaces": Table(rows.interfaces(now), "timestamp"),
            "device_availability_history": Table(rows.availability(now), "changed_at"),
            CAMERAS: Table(
                rows.cameras(now),
                "updated_at",
                {"availability": ("availability_status",), "name": ("display_name",)},
                {"availability": ["available", "unavailable"]},
                is_document=True,
            ),
        }
        self._first = dict(self._tables)
        self.tell(name)

    def tell(self, name: str) -> None:
        """Another story. The cameras stay, and so does what was done to them."""
        told = story.tell(name, self._clock())
        changed = {
            entity: replace(self._first[entity], rows=found, shape=tuple(self._first[entity].columns))
            for entity, found in told.tables.items()
        }
        self._tables = self._first | changed
        self._values = told.series
        self.only_cameras = told.only_cameras

    @property
    def cameras(self) -> list[dict]:
        return self._tables[CAMERAS].rows

    def catalog(self) -> dict:
        """The words that the editor offers."""
        entities = {
            name: {
                # "time" is a filter of its own in every query.
                "fields": {"filter": sorted({*table.columns, *table.filters} - {"time"})},
                "enums": table.values,
            }
            for name, table in self._tables.items()
            if name != "flows" or self.has_starrocks
        }
        entities[SERIES] = {"fields": {"filter": ["device_id", "if_index", "metric_name", "metric_type"]}, "enums": {}}
        return {"entities": entities, "control_tokens": CONTROLS}

    def query(self, body: dict) -> dict:
        text, asked = body.get("query"), body.get("limit", 100)
        if not isinstance(text, str) or not text.strip():
            raise BadRequest("missing required field: query")
        if not isinstance(asked, int) or asked < 1:
            raise srql.invalid("limit must be a positive integer")
        now = self._clock()
        query = srql.parse(text, now)
        if query.entity == "flows" and not self.has_starrocks:
            raise BadRequest("starrocks_required")
        if self.only_cameras and query.entity != CAMERAS:
            raise Rejected(403, "forbidden", "You do not have permission to query this entity")
        if query.entity == SERIES:
            return _answer(["timestamp", "series", "value"], _series(query, self._values, now)[:asked], asked)
        table = self._tables.get(query.entity)
        if table is None:
            raise srql.invalid(f"unsupported entity '{query.entity}'")

        found = _sorted(query, table, _found(query, table, now))
        if query.count:
            return _counted(query, table, found)
        start = _offset(body.get("cursor"))
        size = min(query.limit or min(asked, PAGE), MOST)
        page = [{name: row[name] for name in table.columns} for row in found[start : start + size]]
        after = str(start + size) if start + size < len(found) else None
        return _answer(["payload"] if table.is_document else table.columns, page, size, after)

    def change_alert(self, id: str, action: str, body: dict) -> dict:
        """The answer has the alert as it is then. One that another action has settled stays as it is."""
        alert = next((row for row in self._tables["alerts"].rows if row["id"] == id), None)
        if alert is None:
            raise NotFound
        now = self._clock()
        is_open = alert["status"] in OPEN
        done = rows.written(now)
        match action:
            case "acknowledge":
                applies = is_open
                change = {"status": "acknowledged", "acknowledged_by": USER, "acknowledged_at": done}
                change["snooze_until"] = None
            case "resolve":
                applies = is_open or alert["status"] == "acknowledged"
                change = {"status": "resolved", "resolved_by": USER, "resolved_at": done}
            case "snooze":
                if body.get("duration") not in SNOOZE:
                    raise BadRequest("invalid_duration")
                applies = is_open
                change = {"snooze_until": rows.written(now + srql.length(body["duration"]))}
            case "unsnooze":
                until = alert["snooze_until"]
                applies = is_open and until is not None and datetime.fromisoformat(until) > now
                change = {"snooze_until": None}
            case _:
                raise NotFound
        if applies:
            alert.update(change)
        return {"applied": applies, "alert": {name: value for name, value in alert.items() if name not in NOT_ANSWERED}}


def _found(query: srql.Query, table: Table, now: datetime) -> list[dict]:
    checks = []
    for filter in query.filters:
        columns = table.columns_of(filter.key)
        if columns is None:
            raise srql.invalid(f"unsupported filter field for {query.entity}: '{filter.key}'")
        if query.entity == CAMERAS and filter.negated and len(filter.values) > 1:
            raise srql.invalid("unsupported operator for camera_sources text filter: NotIn")
        checks.append((filter, columns))

    def accepts(row: dict) -> bool:
        if query.period and not query.period.has(row[table.time]):
            return False
        answers = [(filter.key, filter.accepts([_value(row, name) for name in names], now)) for filter, names in checks]
        if query.any_severity:
            severities = [answer for key, answer in answers if key.startswith("severity")]
            answers = [(key, answer) for key, answer in answers if not key.startswith("severity")]
            answers.append(("severity", any(severities)))
        return all(answer for _, answer in answers)

    return [row for row in table.rows if accepts(row)]


def _value(row: dict, name: str):
    return row.get("tags", {}).get(name.removeprefix("tags.")) if name.startswith("tags.") else row[name]


# How the server orders the devices by whether they answer.
_RANKS = {"is_available": bool, "availability": ["available", "unavailable", "unknown"].index}


def _sorted(query: srql.Query, table: Table, found: list[dict]) -> list[dict]:
    if query.count:
        return found
    for key, is_descending in reversed(query.sort):
        columns = table.columns_of(key)
        if columns is None:
            raise srql.invalid(f"unsupported sort field for {query.entity}: '{key}'")
        rank = _RANKS.get(key, lambda value: (value is not None, value))
        found = sorted(found, key=lambda row: rank(row[columns[0]]), reverse=is_descending)
    return found


def _counted(query: srql.Query, table: Table, found: list[dict]) -> dict:
    """The largest group first."""
    name, fields = query.count
    if not fields:
        if query.entity == "alerts":
            raise srql.invalid("alerts stats requires a group: use `stats:count() as <alias> by <field>`")
        # The answer to one column has bare values.
        return _answer([name], [len(found)], 1)
    columns = [table.columns_of(field) for field in fields]
    if None in columns:
        raise srql.invalid(f"unsupported field '{fields[columns.index(None)]}' for {query.entity} grouping")
    # A device without a type or a tag is counted, too.
    missing = "Unknown" if table.has_tags else None
    counts = Counter(tuple(_value(row, names[0]) or missing for names in columns) for row in found)
    limit = query.limit or GROUPS
    result = [dict(zip(fields, group)) | {name: count} for group, count in counts.most_common(limit)]
    return _answer(["payload"] if table.counts_are_documents else [*fields, name], result, limit)


def _series(query: srql.Query, value: Callable | None, now: datetime) -> list[dict]:
    """The newest point first, as the apps ask for it, or the oldest."""
    buckets, names = query.values("bucket"), query.values("metric_name")
    if not buckets or not names:
        raise srql.invalid(f"{SERIES} needs bucket and metric_name")
    period = query.period or srql.Period(now - timedelta(hours=24), now)
    step = srql.length(buckets[0])
    found = _points(query, names, period, step) if value is None else _values(query, value, names, period, step)
    return found[::-1] if ("timestamp", False) in query.sort else found


def _points(query: srql.Query, names: list[str], period: srql.Period, step: timedelta) -> list[dict]:
    """The agent of the first host measures it, and every device counts the bytes of its interfaces."""
    is_counter = bool(query.values("if_index"))
    if not is_counter and query.values("device_id") not in ([], [rows.device_uid(1)]):
        return []
    return [
        point
        for name in names
        if name in rows.SERIES and name.startswith("if") == is_counter
        for point in rows.series(name, period.start, period.end, step)
    ]


def _values(query: srql.Query, value: Callable, names: list[str], period: srql.Period, step: timedelta) -> list[dict]:
    """Those of a story, for each device that is asked for."""
    return [
        {"timestamp": rows.written(time), "series": name, "value": found}
        for name in names
        for uid in query.values("device_id")
        for time in rows.times(period.start, period.end, step)
        if (found := value(uid, name, time)) is not None
    ]


def _offset(cursor) -> int:
    if cursor is None:
        return 0
    if not isinstance(cursor, str) or not cursor.isdecimal():
        raise srql.invalid("invalid cursor")
    return int(cursor)


def _answer(columns: list[str], results: list, limit: int, after: str | None = None) -> dict:
    return {
        "results": results,
        "schema": {"columns": columns},
        "pagination": {"next_cursor": after, "prev_cursor": None, "limit": limit},
        "viz": None,
        "error": None,
    }
