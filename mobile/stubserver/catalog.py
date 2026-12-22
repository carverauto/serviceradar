"""Dashboards, panels and query answers from the JSON files of a data directory.

  discovery.json, bootstrap.json
  dashboards/root.json, dashboards/<folder id>.json   a folder; page 1 is <name>.1.json
  authored/<dashboard id>.json, package/<slug>.json   a definition
  panels/<dashboard id>.json                          {panel id: its data answer}
  layers/<dashboard id>/<panel id>.<layer id>.json    the columns and rows of a map layer, and how many the
                                                      server left out; or .arrow with the file itself
  query/<entity>.json                                 `in:<entity>`; cursor c is <entity>.c.json

Favourites are kept in memory, so a change shows in every later answer.
"""

from datetime import datetime, timezone
import json
from pathlib import Path
import re

from arrow_file import arrow_file
import large_map

TIME_RANGES = {"last_1h", "last_6h", "last_24h", "last_7d", "last_30d"}
ENTRY_LISTS = ("dashboards", "templates")


class NotFound(Exception):
    pass


class BadRequest(Exception):
    pass


class Catalog:
    def __init__(self, data: Path):
        self._data = data
        self._favorites: dict[tuple[str, str], bool] = {}

    def discovery(self) -> dict:
        return self._read("discovery")

    def bootstrap(self) -> dict:
        return self._read("bootstrap")

    def folder(self, folder: str | None, page: str) -> dict:
        name = folder or "root"
        answer = self._read("dashboards", name if page == "0" else f"{name}.{page}")
        if name == "root" and page == "1":
            answer["dashboards"] += map(large_map.entry, large_map.NAMES)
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
        if dashboard in large_map.NAMES:
            return large_map.definition(dashboard)
        definition = self._read(kind, dashboard)
        favorite = self._favorites.get((kind, dashboard), definition["favorite"])
        return definition | {"favorite": favorite}

    def panel(self, dashboard: str, panel: str, body: dict) -> dict:
        _check_inputs(body)
        if dashboard in large_map.NAMES:
            answer = large_map.panel(dashboard)
        else:
            answer = self._read("panels", dashboard).get(panel)
        if answer is None:
            raise NotFound
        now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        return {"panel_id": panel, "generated_at": now} | answer

    def layer(self, dashboard: str, panel: str, layer: str, body: dict) -> tuple[bytes, int]:
        """Returns the Arrow file, and how many rows have no position."""
        _check_inputs(body)
        if dashboard in large_map.NAMES:
            return large_map.rows(), 0
        path = self._path("layers", dashboard, f"{panel}.{layer}")
        file = path.with_name(path.name + ".arrow")
        if file.exists():
            return file.read_bytes(), 0
        table = self._read("layers", dashboard, f"{panel}.{layer}")
        return arrow_file(table["columns"], table["rows"]), table.get("unplaced", 0)

    def query(self, body: dict) -> dict:
        entity = re.search(r"\bin:(\w+)", str(body.get("query", "")))
        if entity is None:
            raise BadRequest("missing required field: query")
        cursor = body.get("cursor")
        return self._read("query", f"{entity[1]}.{cursor}" if cursor else entity[1])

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
