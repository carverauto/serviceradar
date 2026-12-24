"""Keeps only the shapes of a GeoJSON file, with coordinates rounded to 0.01 degrees (1 km)."""

import json
import sys


def rounded(coordinates):
    if isinstance(coordinates, list):
        return [rounded(item) for item in coordinates]
    return round(coordinates, 2)


def main(source: str, target: str) -> None:
    with open(source, encoding="utf-8") as file:
        shapes = [feature["geometry"] for feature in json.load(file)["features"]]
    features = [
        {
            "type": "Feature",
            "properties": {},
            "geometry": {"type": shape["type"], "coordinates": rounded(shape["coordinates"])},
        }
        for shape in shapes
    ]
    with open(target, "w", encoding="utf-8") as file:
        json.dump({"type": "FeatureCollection", "features": features}, file, separators=(",", ":"))


main(*sys.argv[1:])
