"""The alerts of the stories. Minutes count as in story_devices.py, and those of the day before are negative."""

from dataclasses import dataclass

YOU = "operator@example.com"
OTHER = "other.operator@example.com"
# How long nobody may acknowledge a critical alert until it is escalated.
PATIENCE = 6


@dataclass(frozen=True)
class Alert:
    title: str
    severity: str
    raised: int
    device: str | None = None
    ended: int | None = None
    acknowledged: tuple[str, int] | None = None
    # The end of the snooze.
    snoozed: int | None = None
    # The metric, its value and its limit.
    metric: tuple[str, float, float] | None = None


LINK = "interface.utilization_percent"
REPLY = "http.response_time_ms"
DISK = "disk.used_percent"
CPU = "cpu.usage_percent"

CORE = Alert("core-sw-01 is offline", "critical", 134, "core-sw-01", ended=200)
WAN = Alert("wan-2 at Oslo is at 91%", "warning", 146, "wan-2", ended=271, metric=(LINK, 91, 85))
FULL = Alert("db-02 disk is 88% full", "warning", -104, "db-02", 545, (YOU, -55), metric=(DISK, 88, 85))
ACCESS_POINT = Alert("ap-12 is offline", "warning", 132, "ap-12", ended=170)
THREE = [
    Alert("core-sw-01 is offline", "critical", 129, "core-sw-01"),
    Alert("dist-sw-11 is offline", "critical", 137, "dist-sw-11"),
    Alert("core-sw-07 is offline", "critical", 148, "core-sw-07"),
]
# What was over before the night. The newest ended first.
EARLIER = [
    Alert("acc-sw-09 is offline", "warning", 29, "acc-sw-09", 47),
    Alert("nas-03 is offline", "warning", -81, "nas-03", -79),
    Alert("booking-api answers in 1400 ms", "warning", -210, "booking-api", -196, metric=(REPLY, 1400, 500)),
    Alert("ap-17 is offline", "warning", -320, "ap-17", -230),
    Alert("wan-2 at Oslo is at 88%", "warning", -430, "wan-2", -401, metric=(LINK, 88, 85)),
    Alert("print-srv-02 answers in 2100 ms", "warning", -560, "print-srv-02", -548, metric=(REPLY, 2100, 500)),
    Alert("vm-host-04 CPU at 96%", "warning", -641, "vm-host-04", -633, metric=(CPU, 96, 90)),
    Alert("wan-2 at Oslo is at 87%", "warning", -700, "wan-2", -660, metric=(LINK, 87, 85)),
    Alert("edge-rtr-03 CPU at 92%", "warning", -706, "edge-rtr-03", -690, metric=(CPU, 92, 90)),
    Alert("badge-srv-01 answers in 1200 ms", "warning", -790, "badge-srv-01", -781, metric=(REPLY, 1200, 500)),
    Alert("Customs gateway does not answer", "critical", -872, None, -838, (OTHER, -866)),
    Alert("wan-2 at Oslo is at 89%", "warning", -925, "wan-2", -880, metric=(LINK, 89, 85)),
    Alert("booking-api answers in 1100 ms", "warning", -1002, "booking-api", -990, metric=(REPLY, 1100, 500)),
    Alert("wan-1 at Vienna is at 86%", "warning", -1010, "wan-1", -955, metric=(LINK, 86, 85)),
    Alert("nas-01 disk is 86% full", "warning", -1200, "nas-01", -1165, metric=(DISK, 86, 85)),
]
NIGHT = [
    WAN,
    CORE,
    Alert("ups-02 is on battery", "warning", 112, "ups-02", 215, (OTHER, 118)),
    Alert("label-svc answers in 900 ms", "warning", 103, "label-svc", 372, (OTHER, 109), metric=(REPLY, 900, 500)),
    FULL,
    Alert("wlan-ctl-05 sends no data", "warning", -684, "wlan-ctl-05", 480, snoozed=480),
    *EARLIER,
]
# The rest of the day until the calm afternoon.
DAY = [
    Alert("dist-sw-02 is offline", "critical", 634, "dist-sw-02", 652, (YOU, 636)),
    Alert("Nightly backup did not finish", "critical", 372, None, 425, (OTHER, 380)),
    *NIGHT,
]


def many(names: list[str]) -> list[Alert]:
    """318 open ones, 24 that are snoozed and 902 that are over. The first of `names` are offline."""
    kinds = [("critical", "is offline")] * 11 + [("warning", "CPU at 92%")] * 241 + [("info", "was restarted")] * 65
    kinds += [("warning", "disk is 88% full")] * 24

    def one(n, severity, text, **more):
        name = names[n % len(names)]
        raised = 140 + n if severity == "critical" else 139 - n % 700
        return Alert(f"{name} {text}", severity, raised, name, **more)

    first = Alert("edge-rtr-21 is offline", "critical", 134, "edge-rtr-21")
    found = [first]
    for n, (severity, text) in enumerate(kinds):
        is_snoozed = n >= len(kinds) - 24
        acknowledged = (OTHER, 151) if severity == "critical" and n > 4 else None
        found.append(one(n, severity, text, snoozed=480 if is_snoozed else None, acknowledged=acknowledged))
    # Seven days, but for the first ones that would not be over yet.
    found += [
        Alert(f"{names[n % len(names)]} CPU at 91%", "warning", -11 * n - 60, names[n % len(names)], -11 * n - 40)
        for n in range(902)
    ]
    return found


def rows(alerts: list[Alert], told: int, uids: dict[str, str], written) -> list[dict]:
    """As the server has them at the minute `told`. `written` makes a time of a minute."""

    def row(number: int, alert: Alert) -> dict:
        is_over = alert.ended is not None and alert.ended <= told
        who, when = alert.acknowledged if alert.acknowledged and alert.acknowledged[1] <= told else (None, None)
        waited = min(told, alert.ended or told, told if when is None else when) - alert.raised
        is_escalated = alert.severity == "critical" and waited > PATIENCE
        status = "resolved" if is_over else "acknowledged" if who else "escalated" if is_escalated else "pending"
        metric, value, limit = alert.metric or (None, None, None)
        # One at once, then one each seven minutes until somebody has it.
        notified = 1 + max(waited, 0) // 7 if alert.severity == "critical" else 1
        return {
            "id": f"00000000-0000-4000-8000-8{number:011}",
            "title": alert.title,
            "description": f"{alert.title} since the last check",
            "severity": alert.severity,
            "status": status,
            "source_type": "device" if alert.device else "event",
            "device_uid": uids.get(alert.device),
            "agent_uid": "agent-site01",
            "metric_name": metric,
            "metric_value": value,
            "threshold_value": limit,
            "comparison": metric and "greater_than",
            "triggered_at": written(alert.raised),
            "escalated_at": written(alert.raised + PATIENCE) if is_escalated else None,
            "escalation_level": int(is_escalated),
            "escalation_reason": f"Not acknowledged for {PATIENCE} minutes" if is_escalated else None,
            "notification_count": notified,
            "last_notification_at": written(alert.raised + 7 * (notified - 1)),
            "acknowledged_at": written(when) if who else None,
            "acknowledged_by": who,
            "resolved_at": written(alert.ended) if is_over else None,
            "resolved_by": "system" if is_over else None,
            "resolution_note": None,
            "snooze_until": written(alert.snoozed) if alert.snoozed and not is_over else None,
        }

    seen = [alert for alert in alerts if alert.raised <= told]
    found = [row(number, alert) for number, alert in enumerate(seen, 1)]
    return sorted(found, key=lambda alert: alert["triggered_at"], reverse=True)
