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


GROUPS = {"": "colors", "field": "field", "map": "map"}


def written(name: str, theme: str) -> dict[str, str]:
    """The colours of one part of tokens.json in one theme, all with eight digits."""
    return {camel(key): color[theme].ljust(9, "f") for key, color in TOKENS[name].items()}


class GeneratorTest(unittest.TestCase):
    def test_swift_colours(self):
        found = {"light": {}, "dark": {}}
        group = ""
        palette = swift_source.write(TOKENS).partition("public enum Palette {")[2].partition("\n}")[0]
        for line in palette.splitlines():
            if nested := re.search(r"enum (\w+) {", line):
                group = nested[1].lower()
            if color := re.search(r"let (\w+) = Color\(light: 0x(\w{8}), dark: 0x(\w{8})\)", line):
                for theme, digits in (("light", color[2]), ("dark", color[3])):
                    found[theme].setdefault(group, {})[color[1]] = "#" + digits.lower()
        for theme, groups in found.items():
            with self.subTest(theme=theme):
                self.assertEqual({group: written(name, theme) for group, name in GROUPS.items()}, groups)

    def test_kotlin_colours(self):
        source = kotlin_source.write(TOKENS)
        for theme in ("light", "dark"):
            found, group = {}, ""
            palette = source.partition(f"val {theme.capitalize()}Palette = Palette(")[2].partition("\n)")[0]
            for line in palette.splitlines():
                if nested := re.search(r"(\w+) = \w+Colors\($", line):
                    group = nested[1]
                elif line.strip() == "),":
                    group = ""
                # Kotlin has the opacity first.
                if color := re.search(r"^ +(\w+) = Color\(0x(\w\w)(\w{6})\),", line):
                    found.setdefault(group, {})[color[1]] = "#" + (color[3] + color[2]).lower()
            with self.subTest(theme=theme):
                self.assertEqual({group: written(name, theme) for group, name in GROUPS.items()}, found)


if __name__ == "__main__":
    unittest.main()
