"""Both apps get the colours of tokens.json, each in its own theme."""

import os
from pathlib import Path
import re
import unittest

import kotlin_source
from source_text import camel
import swift_source
from tokens import load

TOKENS = load(Path(os.environ["TOKENS"]).read_text(encoding="utf-8"))


def hex_color(digits: str) -> str:
    return "#" + digits.lower()


class GeneratorTest(unittest.TestCase):
    def test_swift_colours(self):
        found = {
            name: {"light": hex_color(light), "dark": hex_color(dark)}
            for name, light, dark in re.findall(
                r"let (\w+) = Color\(light: 0x(\w{6}), dark: 0x(\w{6})\)", swift_source.write(TOKENS)
            )
        }
        self.assertEqual({camel(name): color for name, color in TOKENS["colors"].items()}, found)

    def test_kotlin_colours(self):
        source = kotlin_source.write(TOKENS)
        for theme in ("light", "dark"):
            with self.subTest(theme=theme):
                palette = source.partition(f"val {theme.capitalize()}Palette = Palette(")[2].partition("\n)")[0]
                found = {name: hex_color(color) for name, color in re.findall(r"(\w+) = Color\(0xFF(\w{6})\)", palette)}
                self.assertEqual({camel(name): color[theme] for name, color in TOKENS["colors"].items()}, found)


if __name__ == "__main__":
    unittest.main()
