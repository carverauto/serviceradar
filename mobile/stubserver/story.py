"""Stories for the screens of the apps: the state of an installation at one moment, told as if it were now.

The first one is the night of the prototype: 12 of 214 devices went offline at Porto 17 minutes ago.
Everything ages from the moment a story is chosen, and what the user does to an alert stays done.
"""

from collections.abc import Callable
from dataclasses import dataclass, field
from datetime import datetime, timedelta
import math

from errors import BadRequest
import story_alerts
from story_alerts import Alert
from story_devices import MODELS, NOW, OUTAGE, SILENT, SITES, START, Device, devices, large_sites, minutes
from story_logs import logs
from story_ports import interfaces
from explore_rows import SERIES, availability_change, cameras, written

AFTERNOON = 820
# The largest installation has too many devices to give each its interfaces.
MOST_WITH_INTERFACES = 220
MANY_CAMERAS = 2340
# The devices that are online never stopped in so many days.
UNBROKEN = 44


@dataclass(frozen=True)
class Scene:
    devices: list[Device]
    alerts: list[Alert]
    # The minute it is told at.
    told: int = NOW


@dataclass
class Story:
    tables: dict[str, list[dict]] = field(default_factory=dict)
    # The value of a metric of a device at a time. Without it, that of explore_rows.py.
    series: Callable[[str, str, datetime], float | None] | None = None
    # The user has only the right to the cameras.
    only_cameras: bool = False


def _outage() -> Scene:
    return Scene(devices(SITES, OUTAGE, SILENT), story_alerts.NIGHT)


def _calm() -> Scene:
    return Scene(devices(SITES), story_alerts.DAY, AFTERNOON)


def _fault() -> Scene:
    return Scene(devices(SITES, {"ap-12": 132}), [story_alerts.ACCESS_POINT, *story_alerts.EARLIER])


def _unknown() -> Scene:
    return Scene(devices(SITES, silent=SILENT), story_alerts.DAY, AFTERNOON)


def _devices() -> Scene:
    """One device more than in the outage, of which only the name is known."""
    scene = _outage()
    new = Device(len(scene.devices) + 1, "meter-01", "Sensor", "Krakow", is_new=True)
    return Scene([*scene.devices, new], scene.alerts)


def _warnings() -> Scene:
    return Scene(devices(SITES), [story_alerts.WAN, story_alerts.FULL, *story_alerts.EARLIER])


def _three_sites() -> Scene:
    sites = SITES | {"Porto": 62, "Vienna": 88, "Lyon": 44}
    first = {"core-sw-01": 129, "ups-02": 129, "dist-sw-11": 137, "dist-sw-12": 137, "core-sw-07": 148}
    others = {
        ("Porto", "Switch"): minutes((130, 8)),
        ("Porto", "Access Point"): minutes((130, 12), (131, 14)),
        ("Porto", "Camera"): minutes((131, 5)),
        ("Vienna", "Access Point"): minutes((138, 12)),
        ("Vienna", "Camera"): minutes((138, 4)),
        ("Lyon", "Access Point"): minutes((149, 8)),
        ("Lyon", "Camera"): minutes((149, 3)),
    }
    return Scene(devices(sites, first, stopped=others), [*story_alerts.THREE, *story_alerts.EARLIER])


def _very_many() -> Scene:
    others = {
        ("Lisbon", "Router"): minutes((START, 2)),
        ("Lisbon", "Switch"): minutes((135, 26), (136, 12)),
        ("Lisbon", "Access Point"): minutes((135, 60), (136, 96), (137, 44), (139, 14)),
        ("Lisbon", "Camera"): minutes((136, 31), (137, 27)),
        ("Dublin", "Phone"): minutes((-300, 2)),
        ("Hamburg", "Phone"): minutes((-90, 1)),
    }
    found = devices(large_sites(), stopped=others)
    names = [device.name for device in sorted(found[2:900], key=lambda device: device.offline is None)]
    return Scene(found, story_alerts.many(names))


def _without_sites() -> Scene:
    scene = _outage()
    return Scene([Device(**{**vars(one), "site": None}) for one in scene.devices], scene.alerts)


def _one_site() -> Scene:
    return Scene(devices({"Porto": 64}), [], AFTERNOON)


SCENES = {
    "outage": _outage,
    "devices": _devices,
    "calm": _calm,
    "fault": _fault,
    "unknown": _unknown,
    "warnings": _warnings,
    "three_sites": _three_sites,
    "very_many": _very_many,
    "no_sites": _without_sites,
    "one_site": _one_site,
    "empty": lambda: Scene([], []),
    "only_cameras": _outage,
}
# The lists and pages that the UI tests know have no scene.
DEFAULT = "default"
NAMES = (DEFAULT, *SCENES)


def tell(name: str, now: datetime) -> Story:
    if name == DEFAULT:
        return Story()
    if name not in SCENES:
        raise BadRequest(f"unknown story '{name}', use one of {', '.join(NAMES)}")
    scene = SCENES[name]()

    def moment(minute: int) -> datetime:
        return now - timedelta(minutes=scene.told - minute)

    def at(minute: int) -> str:
        return written(moment(minute))

    uids = {device.name: device.uid for device in scene.devices}
    history = _history(scene, uids, at)
    # The newest change of a device is the last one that is set.
    changes = {row["device_uid"]: row["changed_at"] for row in reversed(history)}
    count = {"very_many": MANY_CAMERAS, "empty": 0}.get(name)
    tables = {} if count is None else {"camera_sources": cameras(now, count)}
    return Story(
        tables=tables
        | {
            "devices": [_device(device, scene.told, at, changes.get(device.uid)) for device in scene.devices],
            "alerts": story_alerts.rows(scene.alerts, scene.told, uids, at),
            "logs": logs(scene.devices, scene.told, at),
            "device_availability_history": history,
            "interfaces": [
                port
                for device in scene.devices[:MOST_WITH_INTERFACES]
                for port in interfaces(device, at, scene.told, at(_found(device, scene.told)))
            ],
        },
        series=_series(scene, moment),
        only_cameras=name == "only_cameras",
    )


def _found(device: Device, told: int) -> int:
    return told - 200 * 1440 - device.number


def _device(device: Device, told: int, at, changed: str | None) -> dict:
    stopped = device.offline if device.offline is not None else device.silent
    seen = at(told if stopped is None else stopped - 1)
    found = at(_found(device, told))
    if device.is_new:
        seen = found
    elif changed is None:
        changed = at(told - UNBROKEN * 1440)
    return {
        "uid": device.uid,
        "hostname": device.host,
        "name": device.name,
        "ip": device.ip,
        "mac": f"02:00:5E:{device.number >> 16:02X}:{device.number >> 8 & 255:02X}:{device.number & 255:02X}",
        "type": device.type,
        "device_type": device.type,
        "vendor_name": "Example Vendor",
        "model": MODELS.get(device.type),
        "os": {"name": "Example OS", "version": "2.1"},
        "hw_info": {"serial_number": f"EXAMPLE-{device.number:05}"},
        "discovery_sources": ["mapper", "sweep"],
        "agent_id": "agent-site01",
        "is_active": True,
        "is_available": {"available": True, "unavailable": False}.get(device.state),
        "availability_state": device.state,
        "availability_changed_at": changed,
        "first_seen": found,
        "first_seen_time": found,
        "last_seen": seen,
        "last_seen_time": seen,
        "tags": {"site": device.site} if device.site else {},
    }


def _history(scene: Scene, uids: dict[str, str], at) -> list[dict]:
    """The newest change first. A row closes the time that `from_since` begins."""
    changes = [(device.offline, device.uid, "unavailable") for device in scene.devices if device.offline]
    changes += [(device.silent, device.uid, "unknown") for device in scene.devices if device.silent is not None]
    for alert in scene.alerts:
        if alert.device and alert.title.endswith("is offline") and alert.ended and alert.ended <= scene.told:
            changes.append((alert.raised, uids[alert.device], "unavailable"))
            changes.append((alert.ended, uids[alert.device], "available"))
    before: dict[str, tuple[str, int]] = {}
    rows = []
    for minute, uid, after in sorted(changes):
        state, since = before.get(uid, ("available", scene.told - UNBROKEN * 1440))
        before[uid] = (after, minute)
        rows.append(availability_change(uid, state, at(since), after, at(minute)))
    return rows[::-1]


def _series(scene: Scene, moment) -> Callable[[str, str, datetime], float | None]:
    """The value of a metric of a device at a time, or None where there is no measurement."""
    by_uid = {device.uid: device for device in scene.devices}
    limits = {
        (alert.device, alert.metric[0]): (alert.metric[1], moment(alert.raised))
        for alert in reversed(scene.alerts)
        if alert.metric and (alert.ended is None or alert.ended > scene.told)
    }
    # These devices have a check of their own. The others answer to the sweep.
    checked = {alert.device for alert in scene.alerts if alert.severity == "critical"}

    def value(uid: str, metric: str, time: datetime) -> float | None:
        device = by_uid.get(uid)
        if device is None or device.is_new:
            return None
        stopped = device.offline if device.offline is not None else device.silent
        if stopped is not None and time >= moment(stopped):
            return None
        wave = 1 + math.sin(time.timestamp() / 600 + device.number) / 4
        if metric in ("icmp_response_time_ns", "sweep.host.icmp_response_time_ns"):
            if (metric == "icmp_response_time_ns") != (device.name in checked):
                return None
            left = None if device.offline is None else (moment(device.offline) - time).total_seconds() / 60
            # The last replies of a device that stops take longer and longer.
            return round((2 if left is None or left > 3 else 13 - 2.4 * left) * 1_000_000 * wave)
        if limit := limits.get((device.name, metric)):
            peak, raised = limit
            hours = (time - raised).total_seconds() / 3600
            # It grew to what the alert says, stays there, and was never below a third of it.
            return round(max(peak / 3, min(peak, peak * (1 + hours / 5))) * (1 + (wave - 1) / 40), 2)
        if metric in SERIES and device.type == "Server":
            return round(SERIES[metric] * wave, 2)
        return None

    return value
