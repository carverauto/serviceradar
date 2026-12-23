"""Reads the queries that the apps write, and those that a test types into the editor.

It knows the entity, filters with lists, `!`, `%`, `<` and `>`, `time`, `sort`, `limit` and
`stats:"count() as total by severity,status"`. Everything else is a filter, which the entity may refuse.
"""

from dataclasses import dataclass
from datetime import datetime, timedelta
import ipaddress
import re

from errors import BadRequest

_QUOTED = r'"(?:\\.|[^"\\])*"'
# White space in quotes or brackets does not end a token.
_TOKEN = re.compile(rf'(?:{_QUOTED}|\((?:{_QUOTED}|[^()"])*\)|\[[^\]]*\]|[^\s"()\[\]])+')
_ENTRY = re.compile(rf"{_QUOTED}|[^,]+")
_COUNT = re.compile(r"count\(\) as (\w+)(?: by ([\w.]+(?:,[\w.]+)*))?")
_LAST = re.compile(r"last_(\d+)([mhd])")
_UNITS = {"m": "minutes", "h": "hours", "d": "days"}
# They do not change which rows this server has.
_IGNORED = {"include_deleted", "include_inactive", "include_retired", "latest"}


@dataclass(frozen=True)
class Period:
    start: datetime
    end: datetime

    def has(self, time) -> bool:
        """Also for a value that is no time."""
        try:
            return self.start <= datetime.fromisoformat(time) <= self.end
        except (TypeError, ValueError):
            return False


@dataclass(frozen=True)
class Filter:
    key: str
    values: list[str]
    # `!key:value`, which also accepts a row without a value.
    negated: bool = False

    def accepts(self, values: list, now: datetime) -> bool:
        """The values are those of the columns that the key is about."""
        return any(_matches(value, wanted, now) for value in values for wanted in self.values) != self.negated


@dataclass(frozen=True)
class Query:
    entity: str
    filters: list[Filter]
    period: Period | None
    # The names of columns, and whether the largest comes first.
    sort: list[tuple[str, bool]]
    limit: int | None
    # The name of the number, and the columns to count by.
    count: tuple[str, list[str]] | None
    # A log needs only one of its two severities to be asked for.
    any_severity: bool

    def values(self, key: str) -> list[str]:
        return [value for filter in self.filters if filter.key == key for value in filter.values]


def entity(text: str) -> str | None:
    """What the query searches, also when the rest of it is wrong."""
    names = [token[3:] for token in _TOKEN.findall(text) if token.startswith("in:")]
    return names[-1] if names else None


def parse(text: str, now: datetime) -> Query:
    if _TOKEN.sub("", text).strip():
        raise invalid("unbalanced quotes or brackets")
    fields: dict[str, list[str]] = {}
    filters = []
    for token in _TOKEN.findall(text):
        key, colon, value = token.partition(":")
        if not colon:
            raise invalid(f"expected key:value, got '{token}'")
        values = _values(value)
        if key in ("in", "time", "sort", "limit", "stats", "severity_match"):
            fields[key] = values
        elif key not in _IGNORED:
            filters.append(Filter(key.removeprefix("!"), values, key.startswith("!")))
    if "in" not in fields:
        raise invalid("queries must include an in:<entity> token")

    limit = fields.get("limit", [None])[0]
    if limit is not None and not re.fullmatch(r"[1-9]\d{0,8}", limit):
        raise invalid("limit must be a positive integer")
    return Query(
        entity=fields["in"][0],
        filters=filters,
        period=period(fields["time"][0], now) if "time" in fields else None,
        sort=[_order(name) for name in fields.get("sort", [""])[0].split(",") if name],
        limit=limit and int(limit),
        count=_count(fields["stats"][0]) if "stats" in fields else None,
        any_severity=fields.get("severity_match") == ["any"],
    )


def period(text: str, now: datetime) -> Period:
    if last := _LAST.fullmatch(text):
        return Period(now - length(last[1] + last[2]), now)
    try:
        start, end = map(datetime.fromisoformat, text.removeprefix("[").removesuffix("]").split(","))
    except ValueError:
        raise invalid(f"unsupported time range '{text}'") from None
    if start.tzinfo is None or end.tzinfo is None:
        raise invalid("a time needs its zone")
    return Period(start, end)


def length(text: str) -> timedelta:
    """Of a time as in "15m", "1h" and "7d"."""
    parts = re.fullmatch(r"([1-9]\d{0,3})([mhd])", text)
    if parts is None:
        raise invalid(f"unsupported duration '{text}'")
    return timedelta(**{_UNITS[parts[2]]: int(parts[1])})


def invalid(reason: str) -> BadRequest:
    return BadRequest(f"invalid request: {reason}")


def _values(text: str) -> list[str]:
    entries = _ENTRY.findall(text[1:-1]) if text.startswith("(") else [text]
    return [_unquoted(entry.strip()) for entry in entries]


def _unquoted(text: str) -> str:
    return re.sub(r"\\(.)", r"\1", text[1:-1]) if re.fullmatch(_QUOTED, text) else text


def _order(text: str) -> tuple[str, bool]:
    name, _, direction = text.partition(":")
    return name, direction == "desc"


def _count(text: str) -> tuple[str, list[str]]:
    count = _COUNT.fullmatch(text)
    if count is None:
        raise invalid(f"unsupported stats expression '{text}'")
    return count[1], count[2].split(",") if count[2] else []


def _matches(value, wanted: str, now: datetime) -> bool:
    if value is None:
        return False
    if comparison := re.fullmatch(r"([<>])(=?)(-?\d+(?:\.\d+)?)", wanted):
        if not isinstance(value, (int, float)):
            return False
        limit = float(comparison[3])
        return (comparison[2] == "=" and value == limit) or (value < limit if comparison[1] == "<" else value > limit)
    text = str(value).casefold()
    if _LAST.fullmatch(wanted):
        return period(wanted, now).has(value)
    if "%" in wanted:
        pattern = ".*".join(map(re.escape, wanted.casefold().split("%")))
        return re.fullmatch(pattern, text, re.DOTALL) is not None
    return text == wanted.casefold() or _in_network(text, wanted) or _is_same_mac(text, wanted)


def _in_network(address: str, network: str) -> bool:
    try:
        return "/" in network and ipaddress.ip_address(address) in ipaddress.ip_network(network, strict=False)
    except ValueError:
        return False


def _is_same_mac(one: str, other: str) -> bool:
    digits = [re.sub(r"[:.-]", "", text.casefold()) for text in (one, other)]
    return digits[0] == digits[1] and re.fullmatch(r"[0-9a-f]{12}", digits[0]) is not None
