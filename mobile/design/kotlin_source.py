"""Writes the tokens as Compose constants and as Material 3 colour schemes."""

from source_text import HEADER, block, camel, rgba
from tokens import COLOR_GROUPS, MATERIAL_ROLES, android_size, material_color

WEIGHTS = {"regular": "Normal", "medium": "Medium", "semibold": "SemiBold", "bold": "Bold"}
IMPORTS = """\
import androidx.compose.material3.ColorScheme
import androidx.compose.runtime.Immutable
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.em
import androidx.compose.ui.unit.sp"""


def write(tokens: dict) -> str:
    themes = [text for theme in ("light", "dark") for text in (_palette(tokens, theme), _scheme(tokens, theme))]
    return "\n\n".join(
        [
            HEADER,
            "package com.serviceradar.mobile.design",
            IMPORTS,
            "/** The colours of one theme. [chart] holds the colours for chart series, in order. */\n"
            + _palette_class(tokens),
            *(_group_class(group, tokens[group]) for group in COLOR_GROUPS),
            "/** [foreground] is for text and icons, [fill] for bars, edges and other marks without text. */\n"
            "@Immutable\n"
            "class StatusColors internal constructor(val foreground: Color, val background: Color, val fill: Color)",
            "/** Show the word or the icon with the colour, never the colour alone. [icon] is a drawable resource. */\n"
            + _status(tokens["status"]),
            _type_scale(tokens),
            _sizes("Spacing", tokens["spacing"]),
            _sizes("Radius", tokens["radius"]),
            *themes,
        ]
    ) + "\n"


def _color(color: str) -> str:
    digits = rgba(color)
    return f"Color(0x{digits[6:]}{digits[:6]})"


def _group_name(group: str) -> str:
    return f"{group.capitalize()}Colors"


def _group_class(group: str, colors: dict) -> str:
    fields = [f"val {camel(name)}: Color," for name in colors]
    return block(f"@Immutable\nclass {_group_name(group)} internal constructor(", fields, ")")


def _palette_class(tokens: dict) -> str:
    fields = [
        *(f"val {camel(name)}: Color," for name in tokens["colors"]),
        *(f"val {group}: {_group_name(group)}," for group in COLOR_GROUPS),
        "val chart: List<Color>,",
        *(f"private val {name}: StatusColors," for name in tokens["status"]),
    ]
    cases = [f"Status.{name.upper()} -> {name}" for name in tokens["status"]]
    status = block("fun status(status: Status): StatusColors = when (status) {", cases)
    return block("@Immutable\nclass Palette internal constructor(", fields, block(") {", [status]))


def _status(statuses: dict) -> str:
    return block(
        "enum class Status(val word: String, val icon: Int) {",
        [f'{name.upper()}("{status["word"]}", R.drawable.{status["drawable"]}),' for name, status in statuses.items()],
    )


def _type_scale(tokens: dict) -> str:
    def style(size, line, weight, width):
        family = f", fontFamily = narrowRoboto({width}f), letterSpacing = (-0.012).em" if width < 100 else ""
        return f"TextStyle(fontSize = {size}.sp, lineHeight = {line}.sp, fontWeight = FontWeight.{weight}{family})"

    rows = [
        f"val {camel(name)} = "
        + style(each["android_sp"], each["android_line_sp"], WEIGHTS[each["weight"]], each["width"])
        for name, each in tokens["type"].items()
    ]
    rows += [
        f"val {camel(name)} = " + style(*android_size(each), "Bold", each["width"])
        for name, each in tokens["narrow"].items()
    ]
    return block("object TypeScale {", rows)


def _sizes(name: str, sizes: dict) -> str:
    return block(f"object {name} {{", [f"val {camel(size)} = {sizes[size]}.dp" for size in sizes])


def _palette(tokens: dict, theme: str) -> str:
    def values(colors):
        return [f"{camel(name)} = {_color(color[theme])}," for name, color in colors.items()]

    def status_colors(status):
        return "StatusColors({})".format(
            ", ".join(_color(status[name][theme]) for name in ("foreground", "background", "fill"))
        )

    return block(
        f"val {theme.capitalize()}Palette = Palette(",
        [
            *values(tokens["colors"]),
            *(block(f"{group} = {_group_name(group)}(", values(tokens[group]), "),") for group in COLOR_GROUPS),
            block("chart = listOf(", [f"{_color(color[theme])}," for color in tokens["chart"]], "),"),
            *(f"{name} = {status_colors(status)}," for name, status in tokens["status"].items()),
        ],
        ")",
    )


def _scheme(tokens: dict, theme: str) -> str:
    return block(
        f"val {theme.capitalize()}ColorScheme = ColorScheme(",
        [f"{role} = {_color(material_color(tokens, role, theme))}," for role in MATERIAL_ROLES],
        ")",
    )
