"""Every Swift and Kotlin source is formatted as swift-format and ktlint format it."""

import difflib
import os
from pathlib import Path
import unittest


SOURCES = Path(os.environ["SOURCES_BUILD_FILE"]).parent
FORMATTED = Path(os.environ["FORMATTED_SOURCES"])


class FormatTest(unittest.TestCase):
    def test_sources_are_formatted(self):
        formatted = sorted(path for path in FORMATTED.rglob("*") if path.is_file())
        self.assertEqual({".swift", ".kt"}, {path.suffix for path in formatted} & {".swift", ".kt"})
        diff = []
        for path in formatted:
            name = path.relative_to(FORMATTED)
            before = (SOURCES / name).read_text(encoding="utf-8").splitlines(keepends=True)
            after = path.read_text(encoding="utf-8").splitlines(keepends=True)
            diff += difflib.unified_diff(before, after, f"a/{name}", f"b/{name}")
        if diff:
            self.fail("run `bazel run --config=remote //quality:format` in mobile/\n" + "".join(diff))


if __name__ == "__main__":
    unittest.main()
