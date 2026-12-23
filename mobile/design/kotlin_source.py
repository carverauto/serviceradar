"""Writes the tokens as Compose constants and as Material 3 colour schemes."""

from source_text import HEADER, block, camel
from tokens import MATERIAL_ROLES, material_color

WEIGHTS = {"regular": "Normal", "medium": "Medium", "semibold": "SemiBold", "bold": "Bold"}
IMPORTS = """\
import androidx.compose.material3.ColorScheme
import androidx.compose.runtime.Immutable
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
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
            "@Immutable\nclass StatusColors internal constructor(val foreground: Color, val background: Color)",
            "/** Show the word or the icon with the colour, never the colour alone. [icon] is a drawable resource. */\n"
            + _status(tokens["status"]),
            _type_scale(tokens["type"]),
            _sizes("Spacing", tokens["spacing"]),
            _sizes("Radius", tokens["radius"]),
            *themes,
        ]
    ) + "\n"


def _color(color: str) -> str:
    return f"Color(0xFF{color[1:].upper()})"


def _palette_class(tokens: dict) -> str:
    fields = [
        *(f"val {camel(name)}: Color," for name in tokens["colors"]),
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


def _type_scale(styles: dict) -> str:
    return block(
        "object TypeScale {",
        [
            f"val {camel(name)} = TextStyle(fontSize = {style['android_sp']}.sp, "
            f"lineHeight = {style['android_line_sp']}.sp, fontWeight = FontWeight.{WEIGHTS[style['weight']]})"
            for name, style in styles.items()
        ],
    )


def _sizes(name: str, sizes: dict) -> str:
    return block(f"object {name} {{", [f"val {camel(size)} = {sizes[size]}.dp" for size in sizes])


def _palette(tokens: dict, theme: str) -> str:
    def status_colors(status):
        return f"StatusColors({_color(status['foreground'][theme])}, {_color(status['background'][theme])})"

    return block(
        f"val {theme.capitalize()}Palette = Palette(",
        [
            *(f"{camel(name)} = {_color(color[theme])}," for name, color in tokens["colors"].items()),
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
