"""The devices of the stories: which exist at which site, and which of them stopped when.

A minute counts from the start of the story's day, so 134 is 02:14. The outage begins at 134 and the
stories are told at 151. All names and addresses are invented.
"""

from collections.abc import Iterator
from dataclasses import dataclass
import ipaddress
import itertools

NOW = 151
START = 134
MODELS = {
    "Router": "EX-9",
    "Switch": "EX-48",
    "Access Point": "EX-2",
    "Camera": "EX-C1",
    "Server": "EX-R2",
    "UPS": "EX-U3",
    "Phone": "EX-P1",
    "Firewall": "EX-F1",
}
# What else stands at a site, over and over. The names of the devices count up.
_OTHERS = (
    *(("ap", "Access Point"), ("acc-sw", "Switch"), ("ap", "Access Point"), ("cam", "Camera")),
    *(("ap", "Access Point"), ("phone", "Phone"), ("srv", "Server"), ("ap", "Access Point")),
)
# The devices the alerts are about, which are online unless a story stops them.
_NAMED = {
    "Porto": (
        *(("edge-rtr-01", "Router"), ("core-sw-01", "Switch"), ("core-sw-02", "Switch"), ("ups-02", "UPS")),
        *((f"acc-sw-{n:02}", "Switch") for n in range(3, 8)),
        *((f"ap-{n:02}", "Access Point") for n in range(1, 6)),
        *((f"cam-{n:02}", "Camera") for n in (1, 2)),
    ),
    "Oslo": (("edge-rtr-03", "Router"), ("wan-2", "Router"), ("wlan-ctl-05", "Server"), ("badge-srv-04", "Server")),
    "Vienna": (
        *(("dist-sw-11", "Switch"), ("dist-sw-12", "Switch"), ("dist-sw-02", "Switch"), ("acc-sw-09", "Switch")),
        *(("db-02", "Server"), ("wan-1", "Router")),
    ),
    "Hamburg": (("ap-12", "Access Point"), ("label-svc", "Server"), ("booking-api", "Server"), ("vm-host-04", "Server")),
    "Dublin": (("ap-17", "Access Point"), ("badge-srv-01", "Server")),
    "Lyon": (("core-sw-07", "Switch"), ("nas-03", "Server"), ("print-srv-02", "Server")),
    "Krakow": (("nas-01", "Server"),),
    "Lisbon": (("edge-rtr-21", "Router"), ("edge-rtr-22", "Router")),
}
SITES = {"Porto": 31, "Oslo": 27, "Vienna": 34, "Hamburg": 33, "Dublin": 29, "Lyon": 22, "Krakow": 20, "Palermo": 18}
SILENT = {"wlan-ctl-05": -684, "badge-srv-04": -520}
OUTAGE = {
    **{"core-sw-01": START, "ups-02": START},
    **{"acc-sw-03": 135, "acc-sw-04": 135, "acc-sw-05": 135},
    **{"ap-01": 135, "ap-02": 135, "ap-03": 136, "ap-04": 136, "ap-05": 136},
    **{"cam-01": 136, "cam-02": 136},
}


@dataclass(frozen=True)
class Device:
    number: int
    name: str
    type: str
    site: str | None
    # When it stopped to answer, and when it sent its last data, if it does neither any more.
    offline: int | None = None
    silent: int | None = None
    # Somebody added it, and nothing was ever heard of it.
    is_new: bool = False

    @property
    def uid(self) -> str:
        return f"sr:00000000-0000-4000-8000-9{self.number:011}"

    @property
    def host(self) -> str:
        return f"{self.name}.example.com"

    @property
    def ip(self) -> str:
        """The addresses for examples are too few for the largest installation, so that has IPv6."""
        return f"192.0.2.{self.number}" if self.number < 255 else str(ipaddress.ip_address("2001:db8::") + self.number)

    @property
    def state(self) -> str:
        if self.offline is not None:
            return "unavailable"
        return "unknown" if self.silent is not None or self.is_new else "available"


def devices(
    sites: dict[str, int],
    offline: dict[str, int] | None = None,
    silent: dict[str, int] | None = None,
    stopped: dict[str, Iterator[int]] | None = None,
) -> list[Device]:
    """`offline` and `silent` go by the name of a device. `stopped` has more of a site, by type and site."""
    offline, silent, stopped = offline or {}, silent or {}, stopped or {}
    counts = dict.fromkeys(MODELS, 20)
    found = []
    for site, size in sites.items():
        named = list(_NAMED.get(site, ()))[:size]
        for prefix, kind in itertools.islice(itertools.cycle(_OTHERS), size - len(named)):
            counts[kind] += 1
            named.append((f"{prefix}-{counts[kind]:02}", kind))
        for name, kind in named:
            since = offline.get(name)
            if since is None:
                since = next(stopped.get((site, kind), iter(())), None)
            found.append(Device(len(found) + 1, name, kind, site, since, silent.get(name)))
    return found


def minutes(*steps: tuple[int, int]) -> Iterator[int]:
    """(135, 26), (136, 12) are 26 devices that stopped at 135 and 12 at 136."""
    return itertools.chain.from_iterable(itertools.repeat(at, count) for at, count in steps)


def large_sites() -> dict[str, int]:
    """12,480 devices at 140 sites."""
    small = {f"Site {n:03}": 64 + n % 7 for n in range(1, 138)}
    known = {"Lisbon": 1940, "Dublin": 410, "Hamburg": 96}
    left = 12_480 - sum(small.values()) - sum(known.values())
    return known | small | {"Site 137": small["Site 137"] + left}
