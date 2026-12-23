"""The invented devices, alerts and telemetry of the installation.

Row n of a list is about host n, and the first row is the newest one. A name that starts with "_" is
only there to filter by. The columns are those of the examples in contracts/mobile.
"""

from datetime import datetime, timedelta
import math

HOSTS = 45
REQUESTS = 60
CAMERAS = 24
_SERVICES = ("checkout-api", "orders-api", "payment-api")


def device_uid(n: int) -> str:
    return f"sr:00000000-0000-4000-8000-{100 + n:012}"


def written(time: datetime) -> str:
    return time.strftime("%Y-%m-%dT%H:%M:%SZ")


def devices(now: datetime) -> list[dict]:
    kinds = (("Switch", "EX-48"), ("Router", "EX-9"), ("Access point", "EX-2"))
    states = {2: "unavailable", 3: "unknown"}

    def device(n):
        kind, model = kinds[(n - 1) % len(kinds)]
        state = states.get(n % 10, "available")
        # The last five are new.
        found = now - timedelta(days=2 if n > HOSTS - 5 else 200)
        return {
            "uid": device_uid(n),
            "hostname": _host(n),
            "name": f"{kind} {n}",
            "ip": _ip(n),
            "mac": f"00:00:5E:00:53:{n:02X}",
            "device_type": kind,
            "vendor_name": "Example Vendor",
            "model": model,
            "os": {"name": "Example OS", "version": "2.1"},
            "hw_info": {"serial_number": f"EXAMPLE-{n:04}"},
            "discovery_sources": ["mapper", "sweep"],
            "agent_id": "agent-site01",
            "is_active": True,
            "is_available": {"available": True, "unavailable": False}.get(state),
            "availability_state": state,
            "availability_changed_at": written(now - timedelta(days=2)),
            "first_seen": written(found),
            "first_seen_time": written(found),
            "last_seen_time": written(now - timedelta(minutes=n)),
        }

    return [device(n) for n in range(1, HOSTS + 1)]


def alerts(now: datetime) -> list[dict]:
    """26 open ones, of which the second is snoozed, then 3 that are acknowledged and 3 that are resolved."""
    problems = (
        ("CPU usage is high", "critical", "cpu.usage_percent", 97.5, 90.0),
        ("Disk is almost full", "warning", "disk.used_percent", 91.0, 85.0),
        ("No answer to ping", "critical", None, None, None),
        ("Memory is almost full", "info", "memory.used_percent", 82.0, 80.0),
    )

    def alert(n):
        title, severity, metric, value, threshold = problems[(n - 1) % len(problems)]
        status = "resolved" if n > 29 else "acknowledged" if n > 26 else "escalated" if n % 5 == 1 else "pending"
        triggered = now - timedelta(minutes=20 * n - 10)
        done = {"by": "other.operator@example.com", "at": written(triggered + timedelta(minutes=5))}
        nobody = {"by": None, "at": None}
        acknowledged = done if status in ("acknowledged", "resolved") else nobody
        resolved = done if status == "resolved" else nobody
        return {
            "id": _id(3, n),
            "title": f"{title} on {_host(n)}",
            "description": f"{title} for 5 minutes",
            "severity": severity,
            "status": status,
            "source_type": "device",
            "device_uid": device_uid(n),
            "agent_uid": "agent-site01",
            "metric_name": metric,
            "metric_value": value,
            "threshold_value": threshold,
            "comparison": metric and "greater_than",
            "triggered_at": written(triggered),
            "escalated_at": written(triggered + timedelta(minutes=5)) if status == "escalated" else None,
            "escalation_reason": "Not acknowledged for 5 minutes" if status == "escalated" else None,
            "acknowledged_at": acknowledged["at"],
            "acknowledged_by": acknowledged["by"],
            "resolved_at": resolved["at"],
            "resolved_by": resolved["by"],
            "resolution_note": None,
            "snooze_until": written(now + timedelta(hours=4)) if n == 2 else None,
        }

    return [alert(n) for n in range(1, 33)]


def logs(now: datetime) -> list[dict]:
    """One for each request. Every fourth is an error, and the one after it a warning."""

    def log(n):
        text, severity, number = {
            1: ("failed: connection refused\nwhile calling 192.0.2.20:8443", "ERROR", 17),
            2: ("was slow", "WARN", 13),
        }.get(n % 4, ("was answered", "INFO", 9))
        # A few hosts have several.
        host = (n - 1) % 20 + 1
        return {
            "id": _id(4, n),
            "timestamp": written(_request_time(now, n)),
            "body": f"Request {n} {text}",
            "severity_text": severity,
            "severity_number": number,
            "service_name": _service(n),
            "service_version": "1.4.0",
            "source": "otel",
            "source_ip": _ip(host),
            "scope_name": "http.client",
            "attributes": f'{{"http.method":"POST","request":{n}}}',
            "resource_attributes": f'{{"host.name":"{_host(host)}"}}',
            "trace_id": _trace(n),
            "span_id": _span(n, 1),
            "_device": device_uid(host),
        }

    return [log(n) for n in range(1, REQUESTS + 1)]


def flows(now: datetime) -> list[dict]:
    """The first is outbound, the second inbound and the third internal, and so on. The fifth is the largest."""
    kinds = (
        ("outbound", 6, "TCP", "https", 443, "checkout-api"),
        ("inbound", 6, "TCP", "https", 443, "orders-api"),
        ("internal", 17, "UDP", "dns", 53, None),
    )

    def flow(n):
        direction, number, protocol, app, port, process = kinds[(n - 1) % len(kinds)]
        ends = {"outbound": (_ip(n), "198.51.100.7"), "inbound": ("198.51.100.8", _ip(n)), "internal": (_ip(n), _ip(20))}
        source, destination = ends[direction]
        end = now - timedelta(minutes=n)
        size = 9_000_000 if n == 5 else 1_250_000 - 10_000 * n
        return {
            "id": _id(7, n),
            "time": written(end),
            "device_uid": device_uid(n),
            "src_endpoint_ip": source,
            "dst_endpoint_ip": destination,
            "src_endpoint_port": 50000 + n,
            "dst_endpoint_port": port,
            "protocol_num": number,
            "protocol_name": protocol,
            "protocol_group": protocol.lower(),
            "bytes_total": size,
            "packets_total": size // 700,
            "bytes_in": size // 5,
            "bytes_out": size - size // 5,
            "packets_in": size // 1400,
            "packets_out": size // 700 - size // 1400,
            "sampling_rate": 1,
            "direction_label": direction,
            "sampler_address": "192.0.2.1",
            "flow_source": "netflow",
            "dst_service_label": app,
            "app": app,
            "src_as_number": 64496,
            "dst_as_number": 64497,
            "tcp_flags": 27 if protocol == "TCP" else None,
            "input_snmp": 3,
            "output_snmp": 4,
            "start_time": written(end - timedelta(seconds=30)),
            "end_time": written(end),
            "partition": "default",
            "agent_id": "agent-site01",
            "pid": 4000 + n if process else None,
            "uid": 1000 if process else None,
            "comm": process,
            "cmdline": None,
            "container_id": None,
            "workload_identity": None,
            "public_endpoint": None,
            "attribution_status": None,
        }

    return [flow(n) for n in range(1, HOSTS + 1)]


def events(now: datetime) -> list[dict]:
    kinds = (
        ("Login failed", "Logon", "High", 4, "Failure"),
        ("Configuration changed", "Update", "Medium", 3, "Success"),
        ("Login", "Logon", "Informational", 1, "Success"),
    )

    def event(n):
        text, activity, severity, number, status = kinds[(n - 1) % len(kinds)]
        return {
            "id": _id(5, n),
            "time": written(now - timedelta(minutes=15 * n - 5)),
            "message": f"{text} on {_host(n)}",
            "activity_name": activity,
            "severity": severity,
            "severity_id": number,
            "status": status,
            "log_name": "auth",
            "log_provider": "sshd",
            "device": {"hostname": _host(n), "uid": device_uid(n)},
            "actor": {"user": {"name": "operator"}},
            "src_endpoint": {"ip": "198.51.100.7", "port": 51514},
            "dst_endpoint": {"ip": _ip(n), "port": 22},
            "_uid": device_uid(n),
            "_host": _host(n),
            "_ip": _ip(n),
        }

    return [event(n) for n in range(1, HOSTS + 1)]


def traces(now: datetime) -> list[dict]:
    """Those of the requests in the logs."""

    def trace(n):
        start, millis = _nanos(_request_time(now, n)), _millis(n)
        return {
            "timestamp": written(_request_time(now, n)),
            "trace_id": _trace(n),
            "root_span_id": _span(n, 1),
            "root_span_name": f"POST /orders/{n}",
            "root_service_name": _service(n),
            "start_time_unix_nano": start,
            "end_time_unix_nano": start + int(millis * 1e6),
            "duration_ms": millis,
            "status_code": 2 if _fails(n) else 1,
            "status_message": "connection refused" if _fails(n) else None,
            "span_count": 3,
            "error_count": int(_fails(n)),
        }

    return [trace(n) for n in range(1, REQUESTS + 1)]


def spans(now: datetime) -> list[dict]:
    def span(n, part, name, service, begin, end):
        """`begin` and `end` are parts of the time of the trace."""
        start, nanos = _nanos(_request_time(now, n)), _millis(n) * 1e6
        fails = _fails(n) and part != 2
        return {
            "timestamp": written(_request_time(now, n)),
            "trace_id": _trace(n),
            "span_id": _span(n, part),
            "parent_span_id": None if part == 1 else _span(n, 1),
            "name": name,
            "kind": 2 if part == 1 else 3,
            "service_name": service,
            "start_time_unix_nano": start + int(nanos * begin),
            "end_time_unix_nano": start + int(nanos * end),
            "status_code": 2 if fails else 1,
            "status_message": "connection refused" if fails else None,
            "attributes": '{"http.method":"POST"}',
        }

    return [
        row
        for n in range(1, REQUESTS + 1)
        for row in (
            span(n, 1, f"POST /orders/{n}", _service(n), 0, 1),
            span(n, 2, "SELECT stock", "stock-db", 0.1, 0.3),
            span(n, 3, "POST /payments", "payment-gateway", 0.4, 0.9),
        )
    ]


def metrics(now: datetime) -> list[dict]:
    """How long the requests took."""

    def metric(n):
        return {
            "timestamp": written(_request_time(now, n)),
            "trace_id": _trace(n),
            "span_id": _span(n, 1),
            "service_name": _service(n),
            "span_name": f"POST /orders/{n}",
            "duration_ms": _millis(n),
            "metric_type": "http",
            "http_method": "POST",
            "http_route": f"/orders/{n}",
            "http_status_code": "502" if _fails(n) else "200",
            "is_slow": _is_slow(n),
        }

    return [metric(n) for n in range(1, REQUESTS + 1)]


def interfaces(now: datetime) -> list[dict]:
    """The first host has 12, of which the second is down and the third is disabled. The others have 2."""

    def interface(n, port):
        return {
            "timestamp": written(now),
            "device_id": device_uid(n),
            "device_ip": _ip(n),
            "interface_uid": f"ifindex:{port}",
            "if_index": port,
            "if_name": f"eth{port:02}",
            "if_descr": f"Ethernet {port}",
            "if_alias": "Uplink to SITE02" if port == 1 else None,
            "if_type": 6,
            "if_type_name": "ethernetCsmacd",
            "interface_kind": "physical",
            "speed_bps": 1_000_000_000,
            "mtu": 1500,
            "if_phys_address": f"00:00:5E:00:53:{0x80 + port:02X}",
            "ip_addresses": [_ip(n)] if port == 1 else [],
            "if_admin_status": 2 if port == 3 else 1,
            "if_oper_status": 2 if port in (2, 3) else 1,
            "in_errors": 0.0,
            "out_errors": 0.0,
            "favorited": port == 1,
            "created_at": written(now - timedelta(days=200)),
            "_load": (0.02, 0.01) if port not in (2, 3) else (0, 0),
            "_errors": 0,
            "_stopped": None,
        }

    return [interface(n, port) for n in range(1, HOSTS + 1) for port in range(1, 13 if n == 1 else 3)]


def availability(now: datetime) -> list[dict]:
    """The first host was away for ten minutes."""

    back, away = written(now - timedelta(days=2)), written(now - timedelta(days=2, minutes=10))
    return [
        availability_change(device_uid(1), "unavailable", away, "available", back),
        availability_change(device_uid(1), "available", written(now - timedelta(days=40)), "unavailable", away),
    ]


def availability_change(uid: str, before: str, since: str, after: str, time: str) -> dict:
    return {
        "device_uid": uid,
        "changed_at": time,
        "to_state": after,
        "from_state": before,
        "from_since": since,
        "authority_class": "active_probe",
        "source_kind": "sweep",
        "reporter_agent_id": "agent-site01",
        "rule": "single_reporter",
        "conflict": False,
        "created_at": time,
    }


def cameras(now: datetime, count: int = CAMERAS) -> list[dict]:
    """More than a page. The state of the third is not known, and the second and each tenth after it are offline.

    Of the offline ones only the last has a still, from before it stopped. Two were never recorded, and the
    recordings of the fifth have a long gap. Of the further cameras of the largest installation few are offline.
    """
    others = {3: None, 13: "online", 14: "degraded", 16: "missing"}
    recordings = {5: "long_gap", 6: "none", 22: "none"}

    def camera(n):
        offline = n % 10 == 2 if n <= CAMERAS else n % 400 == 0
        stopped = now - timedelta(minutes=190 if n == 22 else 2000)
        return {
            "id": _id(6, n),
            "device_uid": device_uid(n),
            "display_name": _camera_name(n),
            "vendor": "Example Vendor" if n % 2 else "Example Corp",
            "vendor_camera_id": f"camera-{n}",
            "availability_status": "unavailable" if offline else others.get(n, "available"),
            "availability_reason": None,
            "lifecycle_state": "active",
            "assigned_agent_id": "agent-site01",
            "assigned_gateway_id": "gateway-site01",
            "last_activity_at": written(stopped if offline else now),
            "stream_profiles": [
                {
                    "id": _id(7, n),
                    "profile_name": "main",
                    "vendor_profile_id": "profile-1",
                    "codec_hint": "h264",
                    "container_hint": None,
                    "rtsp_transport": "tcp",
                    "last_seen_at": written(now),
                }
            ],
            "updated_at": written(now),
            "_still": 190 if n == 22 else None if offline else 1,
            "_recordings": recordings.get(n, "each_hour"),
        }

    return [camera(n) for n in range(1, count + 1)]


def _camera_name(n: int) -> str:
    if n > CAMERAS:
        return f"SITE{2 + n % 9:02} hall {n:04}"
    return "SITE01 entrance" if n == 1 else f"SITE01 gate {n:02}"


# What the counters and gauges swing around: percent, or bytes in a second.
SERIES = {
    "cpu.usage_percent": 45,
    "memory.used_percent": 62,
    "disk.used_percent": 71,
    "ifHCInOctets": 2_500_000,
    "ifHCOutOctets": 1_250_000,
}


def series(name: str, start: datetime, end: datetime, step: timedelta) -> list[dict]:
    """A wave, from the newest point to the oldest."""
    return [
        {
            "timestamp": written(time),
            "series": name,
            "value": round(SERIES[name] * (1 + math.sin(time.timestamp() / step.total_seconds() / 6) / 4), 2),
        }
        for time in times(start, end, step)
    ]


def times(start: datetime, end: datetime, step: timedelta) -> list[datetime]:
    """Where the buckets begin, from the newest to the oldest."""
    seconds = int(step.total_seconds())
    first, last = math.ceil(start.timestamp() / seconds), int(end.timestamp() // seconds)
    return [datetime.fromtimestamp(at * seconds, end.tzinfo) for at in range(last, first - 1, -1)]


def _id(kind: int, n: int) -> str:
    return f"00000000-0000-4000-8000-{kind}{n:011}"


def _host(n: int) -> str:
    return f"host{n:02}.example.com"


def _ip(n: int) -> str:
    return f"192.0.2.{n}"


def _service(n: int) -> str:
    return _SERVICES[(n - 1) % len(_SERVICES)]


def _trace(n: int) -> str:
    return f"a{n:031x}"


def _span(n: int, part: int) -> str:
    return f"b{n:014x}{part}"


def _request_time(now: datetime, n: int) -> datetime:
    return now - timedelta(minutes=10 * n - 5)


def _nanos(time: datetime) -> int:
    return int(time.timestamp()) * 1_000_000_000


def _fails(n: int) -> bool:
    return n % 4 == 1


def _is_slow(n: int) -> bool:
    return n % 4 == 2


def _millis(n: int) -> float:
    return 1250.5 if _is_slow(n) else 20.0 + n
