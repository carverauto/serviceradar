"""Text and icons are readable on every surface, in both themes (WCAG 2.2, 1.4.3 and 1.4.11)."""

import os
from pathlib import Path
import unittest

from tokens import MATERIAL_ROLES, load, material_color

TOKENS = load(Path(os.environ["TOKENS"]).read_text(encoding="utf-8"))
THEMES = ("light", "dark")
TEXT_RATIO = 4.5
ICON_RATIO = 3.0

# What each colour is for. A colour that is in no group fails the test below.
SURFACES = {"canvas", "surface", "subtle", "selected"}
TEXT = {"ink", "muted", "brand"}
TEXT_ON = {"on_brand": "brand"}
CONTROL_EDGES = {"outline"}
DECORATION = {"line"}


def luminance(color: str) -> float:
    channels = (int(color[start : start + 2], 16) / 255 for start in (1, 3, 5))
    red, green, blue = (c / 12.92 if c <= 0.04045 else ((c + 0.055) / 1.055) ** 2.4 for c in channels)
    return 0.2126 * red + 0.7152 * green + 0.0722 * blue


def contrast(one: str, other: str) -> float:
    darker, lighter = sorted((luminance(one), luminance(other)))
    return (lighter + 0.05) / (darker + 0.05)


class ContrastTest(unittest.TestCase):
    def check(self, pairs, minimum):
        for name, front, back in pairs:
            with self.subTest(pair=name):
                ratio = contrast(front, back)
                self.assertGreaterEqual(ratio, minimum, f"{front} on {back} is {ratio:.2f}:1")

    def test_the_formula_matches_published_values(self):
        self.assertAlmostEqual(21, contrast("#000000", "#ffffff"))
        self.assertAlmostEqual(4.54, contrast("#767676", "#ffffff"), places=2)

    def test_every_colour_has_a_purpose(self):
        self.assertEqual(
            set(TOKENS["colors"]), SURFACES | TEXT | set(TEXT_ON) | CONTROL_EDGES | DECORATION
        )

    def test_text(self):
        colors = TOKENS["colors"]
        pairs = [(text, surface) for text in TEXT for surface in SURFACES] + list(TEXT_ON.items())
        self.check(
            [
                (f"{text} on {back}, {theme}", colors[text][theme], colors[back][theme])
                for text, back in sorted(pairs)
                for theme in THEMES
            ],
            TEXT_RATIO,
        )

    def test_status(self):
        for name, status in TOKENS["status"].items():
            backs = {"its background": status["background"]}
            backs |= {surface: TOKENS["colors"][surface] for surface in sorted(SURFACES)}
            self.check(
                [
                    (f"{name} on {back}, {theme}", status["foreground"][theme], color[theme])
                    for back, color in backs.items()
                    for theme in THEMES
                ],
                TEXT_RATIO,
            )

    def test_control_edges_and_chart_series(self):
        colors = TOKENS["colors"]
        drawn = {name: colors[name] for name in CONTROL_EDGES}
        drawn |= {f"chart {index}": color for index, color in enumerate(TOKENS["chart"])}
        self.check(
            [
                (f"{name} on {surface}, {theme}", color[theme], colors[surface][theme])
                for name, color in drawn.items()
                for surface in sorted(SURFACES)
                for theme in THEMES
            ],
            ICON_RATIO,
        )

    def test_material_roles(self):
        pairs = [(role, role[2].lower() + role[3:]) for role in MATERIAL_ROLES if role.startswith("on")]
        pairs = [(role, back.replace("FixedVariant", "Fixed")) for role, back in pairs]
        pairs += [("inverseOnSurface", "inverseSurface"), ("inversePrimary", "inverseSurface")]
        pairs += [
            (text, back)
            for text in ("onSurface", "onSurfaceVariant", "primary", "error")
            for back in MATERIAL_ROLES
            if back.startswith("surface") and back != "surfaceTint"
        ]
        self.check(
            [
                (f"{text} on {back}, {theme}", *(material_color(TOKENS, role, theme) for role in (text, back)))
                for text, back in pairs
                for theme in THEMES
            ],
            TEXT_RATIO,
        )


if __name__ == "__main__":
    unittest.main()
