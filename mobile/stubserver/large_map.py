"""Temporary: 20,000 invented points for measuring a map."""

from functools import cache
import random

from arrow_file import arrow_file

NAMES = ("large-map", "large-plain-map")
_HUBS = ((-73.8, 40.6), (-122.4, 37.6), (-46.5, -23.4), (4.8, 52.3), (28.2, -26.1), (77.1, 28.6), (140.4, 35.8), (0, 12))


@cache
def rows() -> bytes:
    numbers = random.Random(1)
    points = [[-170, -50, 1], [170, 65, 1]]
    while len(points) < 20_000:
        longitude, latitude = _HUBS[len(points) % len(_HUBS)]
        points.append([longitude + numbers.gauss(0, 5), latitude + numbers.gauss(0, 4), numbers.randint(1, 400)])
    return arrow_file([{"name": name, "type": "Float64"} for name in ("longitude", "latitude", "clients")], points)


def definition(dashboard: str) -> dict:
    layout = {"x": 0, "y": 0, "w": 12, "h": 8}
    panel = {"id": "map", "title": "Points", "type": "map", "layout": layout, "refresh_seconds": 0}
    return entry(dashboard) | {"folder": None, "variables": [], "panels": [panel], "basemap": None}


def entry(dashboard: str) -> dict:
    return {
        "type": "package",
        "id": dashboard,
        "title": dashboard.replace("-", " "),
        "description": None,
        "favorite": False,
        "template": False,
        "native": True,
        "folder_id": None,
        "path": [],
        "web_path": f"/dashboards/{dashboard}",
    }


def panel(dashboard: str) -> dict:
    layer = {
        "id": "points",
        "type": "scatterplot",
        "position": ["longitude", "latitude"],
        "radius": 5,
        "fill_color": "critical",
    }
    if dashboard == "large-map":
        layer["cluster"] = {
            "radius_pixels": 50,
            "disable_at_zoom": 7,
            "aggregate_fields": ["clients"],
            "fill_color": "critical",
        }
    data = {"kind": "map", "fit": True, "view": None, "layers": [layer]}
    return {"type": "map", "error": None, "data": data}
