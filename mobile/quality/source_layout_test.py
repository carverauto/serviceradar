"""Source files stay short, and nothing the apps ship contains test code.

The files come from a walk of the module (sources.bzl). What ships comes from the build
graph (//quality:shipped_sources), so a file cannot avoid the check by its name or place.
Shipped code is Swift or Kotlin, so it cannot avoid the check by its language either.
"""

import os
from pathlib import Path
import re
import unittest


SOURCES = Path(os.environ["SOURCES_BUILD_FILE"]).parent
MAX_LINES = 600
CHECKED_LANGUAGES = {".swift", ".kt"}
# The other languages that the Android and Apple rules compile.
OTHER_LANGUAGES = {".aidl", ".c", ".cc", ".cpp", ".cxx", ".h", ".hh", ".hpp", ".java", ".m", ".mm", ".s"}

SWIFT_TEST_CODE = re.compile(
    r"^\s*(?:@\w+\s+)*(?:\w+\s+)?import\s+(?:\w+\s+)?(?:Testing|XCTest|PropertyBased|SnapshotTesting)\b"
    r"|^\s*@testable\b"
    r"|#Preview\b|\bPreviewProvider\b"
)
# Package names, because Kotlin can use a class by its full name without an import.
KOTLIN_TEST_CODE = re.compile(
    r"\b(?:org\.junit|junit\.framework|kotlin\.test|kotlinx\.coroutines\.test|io\.kotest|io\.mockk"
    r"|org\.mockito|org\.robolectric|com\.github\.takahirom\.roborazzi|com\.code_intelligence"
    r"|androidx\.test|androidx\.compose\.ui\.test|androidx\.compose\.ui\.tooling\.preview)\b"
)
DECLARATION = re.compile(
    r"\b(?:class|struct|actor|enum|protocol|interface|object|typealias|func|fun|let|var|val)\s+"
    r"(?:<[^>]*>\s*)?(?:\w+\.)*(\w+)"
)
NAME_WORD = re.compile(r"[A-Z]?[a-z]+|[A-Z]+(?![a-z])")
TEST_DOUBLE_WORDS = {"dummy", "fake", "fixture", "fixtures", "mock", "spy", "stub"}


def is_test_code(line: str, suffix: str) -> bool:
    if (SWIFT_TEST_CODE if suffix == ".swift" else KOTLIN_TEST_CODE).search(line):
        return True
    return any(
        TEST_DOUBLE_WORDS & {word.lower() for word in NAME_WORD.findall(name)}
        for name in DECLARATION.findall(line)
    )


def in_languages(names, suffixes: set[str]) -> set[str]:
    return {name for name in names if Path(name).suffix.lower() in suffixes}


def read_lines(name: str) -> list[str]:
    return (SOURCES / name).read_text(encoding="utf-8").splitlines()


class SourceLayoutTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.sources = {
            path.relative_to(SOURCES).as_posix()
            for path in SOURCES.rglob("*")
            if path.suffix in CHECKED_LANGUAGES
        }
        labels = Path(os.environ["SHIPPED_SOURCES"]).read_text(encoding="utf-8").splitlines()
        cls.shipped_files = {label.removeprefix("//").replace(":", "/").lstrip("/") for label in labels}
        cls.shipped = in_languages(cls.shipped_files, CHECKED_LANGUAGES)

    def test_both_views_see_the_sources_of_both_apps(self):
        self.assertEqual(CHECKED_LANGUAGES, {Path(name).suffix for name in self.shipped})
        self.assertEqual(set(), self.shipped - self.sources)

    def test_the_apps_ship_no_other_language(self):
        # Not only code: the query must list files of every type for this check to work.
        self.assertIn("android/app/AndroidManifest.xml", self.shipped_files)
        found = in_languages(self.shipped_files, OTHER_LANGUAGES)
        self.assertEqual(set(), found, "write shipped code in Swift or Kotlin")

    def test_no_file_is_longer_than_the_limit(self):
        lengths = {name: len(read_lines(name)) for name in sorted(self.sources)}
        too_long = {name: length for name, length in lengths.items() if length > MAX_LINES}
        self.assertEqual({}, too_long, f"split these files; the limit is {MAX_LINES} lines")

    def test_shipped_files_contain_no_test_code(self):
        found = [
            f"{name}:{number}: {line.strip()}"
            for name in sorted(self.shipped & self.sources)
            for number, line in enumerate(read_lines(name), start=1)
            if is_test_code(line, Path(name).suffix)
        ]
        self.assertEqual([], found, "move test code to a test target")


class TestCodeDetectionTest(unittest.TestCase):
    def test_test_code_is_recognized(self):
        for suffix, line in (
            (".swift", "import Testing"),
            (".swift", "@testable import ServiceRadarCore"),
            (".swift", "@preconcurrency internal import XCTest"),
            (".swift", "import struct PropertyBased.Gen"),
            (".swift", "#Preview {"),
            (".swift", "struct ConnectPreviews: PreviewProvider {"),
            (".swift", "final class MockSession: Session {"),
            (".swift", "    static let deviceFixtures = [Device]()"),
            (".kt", "import org.junit.Test"),
            (".kt", "    kotlin.test.assertEquals(1, count)"),
            (".kt", "import androidx.compose.ui.tooling.preview.Preview"),
            (".kt", "internal object FakeClock : Clock"),
            (".kt", "fun Device.Companion.stubOnline() = Device()"),
        ):
            with self.subTest(line=line):
                self.assertTrue(is_test_code(line, suffix))

    def test_product_code_is_allowed(self):
        for suffix, line in (
            (".swift", "import Foundation"),
            (".swift", "struct CameraPreview: View {"),
            (".swift", "    let latestTesting = connection.isTesting"),
            (".kt", "import androidx.compose.ui.Modifier"),
            (".kt", "class SpyglassIcon"),
            (".kt", "    val testedAt: Instant"),
        ):
            with self.subTest(line=line):
                self.assertFalse(is_test_code(line, suffix))


if __name__ == "__main__":
    unittest.main()
