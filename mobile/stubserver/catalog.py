"""Dashboards and panels from the JSON files of a data directory.

  discovery.json, bootstrap.json
  dashboards/root.json, dashboards/<folder id>.json   a folder; page 1 is <name>.1.json
  authored/<dashboard id>.json, package/<slug>.json   a definition
  panels/<dashboard id>.json                          {panel id: its data answer}
  layers/<dashboard id>/<panel id>.<layer id>.json    the columns and rows of a map layer, and how many the
                                                      server left out; or .arrow with the file itself

Favourites are kept in memory, so a change shows in every later answer.
"""

from datetime import datetime, timezone
import json
from pathlib import Path
import re

from arrow_file import arrow_file
from errors import BadRequest, NotFound

TIME_RANGES = {"last_1h", "last_6h", "last_24h", "last_7d", "last_30d"}
ENTRY_LISTS = ("dashboards", "templates")


class Catalog:
    def __init__(self, data: Path):
        self._data = data
        self._favorites: dict[tuple[str, str], bool] = {}
        self.has_starrocks = False
        self.has_live_view = True
        # The user has only the right to the cameras.
        self.only_cameras = False

    def discovery(self) -> dict:
        return self._read("discovery")

    def bootstrap(self) -> dict:
        answer = self._read("bootstrap")
        if self.has_starrocks:
            [flows] = [feature for feature in answer["features"] if feature["id"] == "flows"]
            flows.update(available=True, reason=None)
        if not self.has_live_view:
            [live] = [feature for feature in answer["features"] if feature["id"] == "camera_live_view"]
            live.update(available=False, reason="webrtc_disabled")
        if self.only_cameras:
            for feature in answer["features"]:
                if not feature["id"].startswith("camera"):
                    feature.update(available=False, reason="permission_required")
            answer["permissions"] = [name for name in answer["permissions"] if name.startswith("devices.cameras.")]
            answer["home_dashboard"] = None
        return answer

    def folder(self, folder: str | None, page: str) -> dict:
        name = folder or "root"
        answer = self._read("dashboards", name if page == "0" else f"{name}.{page}")
        for entries in ENTRY_LISTS:
            answer[entries] = [self._current(entry) for entry in answer[entries]]
        is_first_root_page = folder is None and page == "0"
        answer["favorites"] = [e for e in self._entries() if e["favorite"]] if is_first_root_page else []
        return answer

    def search(self, text: str) -> dict:
        def matches(item):
            return text.casefold() in item["title"].casefold()

        folders = {folder["id"]: folder for level in self._levels() for folder in level["folders"]}
        return {
            "folders": [folder for folder in folders.values() if matches(folder)],
            "dashboards": [entry for entry in self._entries() if matches(entry)],
            "next_page": None,
        }

    def set_favorite(self, body: dict) -> dict:
        key, favorite = (body.get("type"), body.get("id")), body.get("favorite")
        if not isinstance(favorite, bool):
            raise BadRequest("favorite must be a boolean")
        if key not in {_key(entry) for entry in self._entries()}:
            raise NotFound
        self._favorites[key] = favorite
        return {"favorite": favorite}

    def definition(self, kind: str, dashboard: str) -> dict:
        definition = self._read(kind, dashboard)
        favorite = self._favorites.get((kind, dashboard), definition["favorite"])
        return definition | {"favorite": favorite}

    def panel(self, dashboard: str, panel: str, body: dict) -> dict:
        _check_inputs(body)
        answer = self._read("panels", dashboard).get(panel)
        if answer is None:
            raise NotFound
        now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        return {"panel_id": panel, "generated_at": now} | answer

    def layer(self, dashboard: str, panel: str, layer: str, body: dict) -> tuple[bytes, int]:
        """Returns the Arrow file, and how many rows have no position."""
        _check_inputs(body)
        path = self._path("layers", dashboard, f"{panel}.{layer}")
        file = path.with_name(path.name + ".arrow")
        if file.exists():
            return file.read_bytes(), 0
        table = self._read("layers", dashboard, f"{panel}.{layer}")
        return arrow_file(table["columns"], table["rows"]), table.get("unplaced", 0)

    def _levels(self) -> list[dict]:
        return [json.loads(path.read_text("utf-8")) for path in sorted(self._data.glob("dashboards/*.json"))]

    def _entries(self) -> list[dict]:
        """Every dashboard once, wherever it is listed."""
        entries = {_key(entry): entry for level in self._levels() for name in ENTRY_LISTS for entry in level[name]}
        return [self._current(entry) for entry in entries.values()]

    def _current(self, entry: dict) -> dict:
        return entry | {"favorite": self._favorites.get(_key(entry), entry["favorite"])}

    def _path(self, *names: str) -> Path:
        # Names come from the request, so they may not leave the directory.
        if not all(re.fullmatch(r"[\w-]+(\.[\w-]+)?", name) for name in names):
            raise NotFound
        return self._data.joinpath(*names)

    def _read(self, *names: str) -> dict:
        path = self._path(*names)
        try:
            return json.loads(path.with_name(path.name + ".json").read_text("utf-8"))
        except FileNotFoundError:
            raise NotFound from None


def _check_inputs(body: dict) -> None:
    variables, time = body.get("variables", {}), body.get("time")
    if not isinstance(variables, dict) or not all(isinstance(value, str) for value in variables.values()):
        raise BadRequest("variables must map names to strings")
    if time is not None and time not in TIME_RANGES:
        raise BadRequest("time is not a known range")


def _key(entry: dict) -> tuple[str, str]:
    return entry["type"], entry["id"]
