"""A bad token file stops the build with a message that names the entry."""

import copy
import json
import os
from pathlib import Path
import unittest

from tokens import TokenError, load

TEXT = Path(os.environ["TOKENS"]).read_text(encoding="utf-8")


class TokensTest(unittest.TestCase):
    def assert_refused(self, message, *path, value=None, remove=False):
        """Changes the entry at `path` in the real file and expects `message`."""
        tokens = copy.deepcopy(json.loads(TEXT))
        parent = tokens
        for key in path[:-1]:
            parent = parent[key]
        if remove:
            del parent[path[-1]]
        else:
            parent[path[-1]] = value
        with self.subTest(path=path, value=value), self.assertRaisesRegex(TokenError, message):
            load(json.dumps(tokens))

    def test_missing_entries(self):
        self.assert_refused("tokens: missing chart", "chart", remove=True)
        self.assert_refused("colors: missing ink", "colors", "ink", remove=True)
        self.assert_refused(r"colors\.ink: missing dark", "colors", "ink", "dark", remove=True)
        self.assert_refused("field: missing calm", "field", "calm", remove=True)
        self.assert_refused("status: missing unknown", "status", "unknown", remove=True)
        self.assert_refused(r"status\.ok: missing word", "status", "ok", "word", remove=True)

    def test_unknown_entries(self):
        self.assert_refused("colors: unknown inc", "colors", "inc", value={"light": "#000000", "dark": "#ffffff"})
        self.assert_refused("status: unknown maintenance", "status", "maintenance", value={})

    def test_values_that_would_not_compile_or_draw(self):
        for color in ("#fff", "#0C1D22", "0c1d22", "#0c1d22f", None):
            self.assert_refused(r"colors\.ink\.light", "colors", "ink", "light", value=color)
        for size in (0, -4, 1.5, "8", True):
            self.assert_refused(r"spacing\.small", "spacing", "small", value=size)
        self.assert_refused(r"type\.body\.ios_style", "type", "body", "ios_style", value="bodyLarge")
        self.assert_refused(r"type\.body\.weight", "type", "body", "weight", value="heavy")
        self.assert_refused("line is lower", "type", "body", "android_line_sp", value=12)
        self.assert_refused("line is lower", "narrow", "verdict", "line", value=12)
        self.assert_refused(r"narrow\.verdict\.width", "narrow", "verdict", "width", value=60)
        self.assert_refused("missing android_line", "narrow", "page_title", "android_line", remove=True)
        self.assert_refused(r"radius\.extra-large", "radius", "extra-large", value=20)
        self.assert_refused(r"status\.ok\.word", "status", "ok", "word", value='OK"')
        self.assert_refused("chart", "chart", value=[])

    def test_statuses_that_only_colour_tells_apart(self):
        for field, value in (
            ("word", "Critical"),
            ("sf_symbol", "exclamationmark.octagon.fill"),
            ("drawable", "status_critical"),
        ):
            self.assert_refused(f"same {field}", "status", "warning", field, value=value)

    def test_a_name_listed_twice(self):
        with self.assertRaisesRegex(TokenError, "listed twice: light"):
            load(TEXT.replace('{"light"', '{"light": "#000000", "light"', 1))


if __name__ == "__main__":
    unittest.main()
