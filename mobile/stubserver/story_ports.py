"""The interfaces of the devices in the stories, and what they carry.

A switch has 48 ports, an aggregate and a VLAN. The numbers of core-sw-02 stay the same in every story:
two named ports are down, two have errors, four are switched off, and every fifth has nothing connected.
"""

from datetime import datetime
import math

from story_devices import Device

GIGABIT = 1_000_000_000
# One whose interfaces nobody could read.
WITHOUT_PORTS = {"acc-sw-09"}
_COUNTS = {"Switch": 48, "Router": 24}
# The port, its name for people, and whether somebody marked it.
_NAMED = {1: ("Uplink", True), 2: ("To dist-sw-02", False), 7: ("Link to wan-1", True), 12: ("ap-03", False)}
_DOWN = {7, 12}
# Errors in a second.
_ERRORS = {3: 0.4, 18: 0.02}
_LOAD = {1: (0.62, 0.21), 2: (0.31, 0.08), 3: (0.05, 0.12)}


def interfaces(device: Device, at, told: int, found: str) -> list[dict]:
    """`at` writes a minute of the story. The rows of a device that stopped are as old as its last answer."""
    if device.name in WITHOUT_PORTS or device.is_new:
        return []
    stopped = device.offline if device.offline is not None else device.silent
    read = at(told if stopped is None else stopped - 1)
    ports = [_port(device, number) for number in range(1, _COUNTS.get(device.type, 1) + 1)]
    if device.type == "Switch":
        ports += [
            _virtual(49, "ae0", 161, "ieee8023adLag", "aggregate", 2 * GIGABIT, (0.4, 0.12)),
            _virtual(50, "vlan10", 135, "l2vlan", "virtual", None, (0, 0)),
        ]
    common = {"timestamp": read, "device_id": device.uid, "device_ip": device.ip, "created_at": found}
    return [common | port | {"_stopped": None if stopped is None else at(stopped)} for port in ports]


def _port(device: Device, number: int) -> dict:
    is_switch = device.type == "Switch"
    alias, is_favorite = _NAMED.get(number, (None, False)) if is_switch else ("Uplink" if number == 1 else None, False)
    is_core = device.name == "core-sw-02"
    is_down = number % 5 == 0 or (is_core and number in _DOWN)
    is_off = is_core and number > 44
    if not is_core and number in _DOWN:
        alias, is_favorite = None, False
    load = (0, 0) if is_down or is_off else _LOAD.get(number, (0.001 * (number % 7), 0.002 * (number % 3)))
    errors = _ERRORS.get(number, 0) if is_core else 0
    return {
        "interface_uid": f"ifindex:{number}",
        "if_index": number,
        "if_name": f"ge-0/0/{number}",
        "if_descr": f"Ethernet {number}",
        "if_alias": alias,
        "if_type": 6,
        "if_type_name": "ethernetCsmacd",
        "interface_kind": "physical",
        "speed_bps": GIGABIT,
        "mtu": 1500,
        "if_phys_address": f"02:00:5F:{device.number >> 8 & 255:02X}:{device.number & 255:02X}:{number:02X}",
        "ip_addresses": [device.ip] if number == 1 else [],
        "if_admin_status": 2 if is_off else 1,
        "if_oper_status": 2 if is_down or is_off else 1,
        # Everything since the start of the device, also what is long over.
        "in_errors": 1204.0 if errors else 3.0,
        "out_errors": 0.0,
        "favorited": is_favorite,
        "_load": load,
        "_errors": errors,
    }


def _virtual(number: int, name: str, kind: int, kind_name: str, group: str, speed: int | None, load) -> dict:
    return {
        "interface_uid": f"ifindex:{number}",
        "if_index": number,
        "if_name": name,
        "if_descr": name,
        "if_alias": None,
        "if_type": kind,
        "if_type_name": kind_name,
        "interface_kind": group,
        "speed_bps": speed,
        "mtu": 1500,
        "if_phys_address": None,
        "ip_addresses": [],
        "if_admin_status": 1,
        "if_oper_status": 1,
        "in_errors": 0.0,
        "out_errors": 0.0,
        "favorited": False,
        "_load": load,
        "_errors": 0,
    }


def rate(port: dict, metric: str, time: datetime) -> float | None:
    """Bytes or errors in a second, or None where the server has no measurement."""
    stopped = port["_stopped"]
    if stopped is not None and time >= datetime.fromisoformat(stopped):
        return None
    if metric in ("ifInErrors", "ifOutErrors"):
        return port["_errors"] if metric == "ifInErrors" else 0
    if metric not in ("ifHCInOctets", "ifHCOutOctets"):
        return None
    share = port["_load"]["Out" in metric]
    wave = 1 + math.sin(time.timestamp() / 600 + port["if_index"]) / 8
    return round(share * (port["speed_bps"] or GIGABIT) / 8 * wave, 2)
