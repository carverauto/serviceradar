"""Reads and checks tokens.json, and gives each Material 3 role its colour."""

import json
import re


class TokenError(ValueError):
    pass


STATUSES = ("ok", "warning", "critical", "unknown")
WEIGHTS = ("regular", "medium", "semibold", "bold")
IOS_STYLES = (
    "largeTitle",
    "title",
    "title2",
    "title3",
    "headline",
    "body",
    "callout",
    "subheadline",
    "footnote",
    "caption",
    "caption2",
)

# Material 3 role: a colour name, "status.foreground", "status.background", or
# "other.<colour>" for the colour of the opposite theme. Every role has an entry, so
# nothing falls back to Material's own purple.
MATERIAL_ROLES = {
    "primary": "brand",
    "onPrimary": "on_brand",
    "primaryContainer": "subtle",
    "onPrimaryContainer": "ink",
    "inversePrimary": "other.brand",
    "secondary": "brand",
    "onSecondary": "on_brand",
    "secondaryContainer": "subtle",
    "onSecondaryContainer": "ink",
    "tertiary": "brand",
    "onTertiary": "on_brand",
    "tertiaryContainer": "subtle",
    "onTertiaryContainer": "ink",
    "background": "canvas",
    "onBackground": "ink",
    "surface": "surface",
    "onSurface": "ink",
    "surfaceVariant": "subtle",
    "onSurfaceVariant": "muted",
    # Raised surfaces keep the surface colour instead of taking a brand tint.
    "surfaceTint": "surface",
    "inverseSurface": "ink",
    "inverseOnSurface": "surface",
    "error": "critical.foreground",
    "onError": "critical.background",
    "errorContainer": "critical.background",
    "onErrorContainer": "critical.foreground",
    "outline": "outline",
    "outlineVariant": "line",
    "scrim": "#000000",
    "surfaceBright": "surface",
    "surfaceDim": "canvas",
    "surfaceContainer": "surface",
    "surfaceContainerHigh": "raised",
    "surfaceContainerHighest": "subtle",
    "surfaceContainerLow": "surface",
    "surfaceContainerLowest": "surface",
    "primaryFixed": "subtle",
    "primaryFixedDim": "subtle",
    "onPrimaryFixed": "ink",
    "onPrimaryFixedVariant": "muted",
    "secondaryFixed": "subtle",
    "secondaryFixedDim": "subtle",
    "onSecondaryFixed": "ink",
    "onSecondaryFixedVariant": "muted",
    "tertiaryFixed": "subtle",
    "tertiaryFixedDim": "subtle",
    "onTertiaryFixed": "ink",
    "onTertiaryFixedVariant": "muted",
}
COLORS = {
    spec.removeprefix("other.")
    for spec in MATERIAL_ROLES.values()
    if not spec.startswith("#") and spec.partition(".")[0] not in STATUSES
} | {"brand_fill", "segment", "selected"}

# The colours of what stands on a red or green field, and those of the base map.
COLOR_GROUPS = {
    "field": {
        "critical",
        "calm",
        "ink",
        "muted",
        "outline",
        "line",
        "selected",
        "on_critical_button",
        "on_calm_button",
    },
    "map": {"land", "border", "sea_deep", "sea", "sea_shallow"},
}


def material_color(tokens: dict, role: str, theme: str) -> str:
    spec = MATERIAL_ROLES[role]
    if spec.startswith("#"):
        return spec
    head, _, tail = spec.partition(".")
    if head == "other":
        return tokens["colors"][tail]["dark" if theme == "light" else "light"]
    if tail:
        return tokens["status"][head][tail][theme]
    return tokens["colors"][head][theme]


def android_size(style: dict) -> tuple[int, int]:
    """The size and the line of a narrow style, which are those of iOS unless Android has its own."""
    return style.get("android_size", style["size"]), style.get("android_line", style["line"])


def load(text: str) -> dict:
    try:
        tokens = json.loads(text, object_pairs_hook=_unique_keys)
    except json.JSONDecodeError as error:
        raise TokenError(f"not JSON: {error}") from error
    _check(tokens)
    return tokens


def _unique_keys(pairs):
    keys = [key for key, _ in pairs]
    repeated = sorted({key for key in keys if keys.count(key) > 1})
    if repeated:
        raise TokenError(f"listed twice: {', '.join(repeated)}")
    return dict(pairs)


def _check(tokens):
    groups = {"colors", "chart", "type", "narrow", "spacing", "radius", "status"}
    _keys("tokens", tokens, groups | COLOR_GROUPS.keys())

    _keys("colors", tokens["colors"], COLORS)
    for name, color in tokens["colors"].items():
        _color(f"colors.{name}", color)

    for group, names in COLOR_GROUPS.items():
        _keys(group, tokens[group], names)
        for name, color in tokens[group].items():
            _color(f"{group}.{name}", color)

    if not isinstance(tokens["chart"], list) or not tokens["chart"]:
        raise TokenError("chart: expected a list of colours")
    for index, color in enumerate(tokens["chart"]):
        _color(f"chart[{index}]", color)

    for name, style in _named("type", tokens["type"]):
        path = f"type.{name}"
        _keys(path, style, {"ios_style", "android_sp", "android_line_sp", "weight", "width"})
        _one_of(f"{path}.ios_style", style["ios_style"], IOS_STYLES)
        _one_of(f"{path}.weight", style["weight"], WEIGHTS)
        _size(f"{path}.android_sp", style["android_sp"])
        _size(f"{path}.android_line_sp", style["android_line_sp"])
        _line(path, style["android_sp"], style["android_line_sp"])
        _width(f"{path}.width", style["width"])

    for name, style in _named("narrow", tokens["narrow"]):
        path = f"narrow.{name}"
        needed = {"size", "line", "width", "ios_style"}
        android = {"android_size", "android_line"}
        _keys(path, style, needed | android if android & style.keys() else needed)
        _one_of(f"{path}.ios_style", style["ios_style"], IOS_STYLES)
        _width(f"{path}.width", style["width"])
        for size in style.keys() - {"ios_style", "width"}:
            _size(f"{path}.{size}", style[size])
        _line(path, style["size"], style["line"])
        _line(path, *android_size(style))

    for group in ("spacing", "radius"):
        for name, size in _named(group, tokens[group]):
            _size(f"{group}.{name}", size)

    _keys("status", tokens["status"], set(STATUSES))
    for name, status in tokens["status"].items():
        path = f"status.{name}"
        _keys(path, status, {"word", "sf_symbol", "drawable", "foreground", "background", "fill"})
        _matches(f"{path}.word", status["word"], r"[A-Za-z][A-Za-z ]*")
        _matches(f"{path}.sf_symbol", status["sf_symbol"], r"[a-z0-9]+(\.[a-z0-9]+)*")
        _matches(f"{path}.drawable", status["drawable"], r"[a-z][a-z0-9_]*")
        _color(f"{path}.foreground", status["foreground"])
        _color(f"{path}.background", status["background"])
        _color(f"{path}.fill", status["fill"])
    # The word and the icon are what tells two statuses apart without colour.
    for field in ("word", "sf_symbol", "drawable"):
        if len({status[field] for status in tokens["status"].values()}) < len(STATUSES):
            raise TokenError(f"status: two statuses have the same {field}")


def _keys(path, value, expected):
    if not isinstance(value, dict):
        raise TokenError(f"{path}: expected an object")
    if missing := expected - value.keys():
        raise TokenError(f"{path}: missing {', '.join(sorted(missing))}")
    if unknown := value.keys() - expected:
        raise TokenError(f"{path}: unknown {', '.join(sorted(unknown))}")


def _named(path, value):
    if not isinstance(value, dict) or not value:
        raise TokenError(f"{path}: expected an object with entries")
    for name in value:
        _matches(f"{path}.{name}", name, r"[a-z][a-z0-9_]*")
    return value.items()


def _color(path, value):
    _keys(path, value, {"light", "dark"})
    for theme, color in value.items():
        _matches(f"{path}.{theme}", color, r"#[0-9a-f]{6}([0-9a-f]{2})?")


def _matches(path, value, pattern):
    if not isinstance(value, str) or not re.fullmatch(pattern, value):
        raise TokenError(f"{path}: {value!r} does not match {pattern}")


def _one_of(path, value, allowed):
    if value not in allowed:
        raise TokenError(f"{path}: {value!r} is not one of {', '.join(allowed)}")


def _size(path, value):
    if type(value) is not int or value <= 0:
        raise TokenError(f"{path}: {value!r} is not a whole number above 0")


def _line(path, size, line):
    if line < size:
        raise TokenError(f"{path}: the line is lower than the text")


def _width(path, value):
    """Percent of the usual width, as far as both SF Pro and Roboto go."""
    if type(value) is not int or not 75 <= value <= 100:
        raise TokenError(f"{path}: {value!r} is not a whole number from 75 to 100")
