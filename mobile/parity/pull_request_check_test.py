"""The pull request check, on real Git repositories."""

import os
from pathlib import Path
import subprocess
import tempfile
import unittest

import pull_request_check

IOS = "mobile/ios/app/Sources/HomeView.swift"
ANDROID = "mobile/android/app/src/HomeScreen.kt"
LINE = "\n\nMobile-Parity: ios-only fixes a crash of SwiftUI"


class PullRequestCheckTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.repository = Path(directory.name)
        self.git("init", "-q", "-b", "staging")
        self.commit("start", "README")
        self.git("checkout", "-q", "-b", "change")

    def git(self, *arguments: str):
        identity = {
            f"GIT_{role}_{key}": value
            for role in ("AUTHOR", "COMMITTER")
            for key, value in (("NAME", "Example"), ("EMAIL", "dev@example.com"))
        }
        environment = {**os.environ, **identity, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
        subprocess.run(["git", *arguments], cwd=self.repository, env=environment, check=True, capture_output=True)

    def commit(self, message: str, *paths: str):
        for path in paths:
            file = self.repository / path
            file.parent.mkdir(parents=True, exist_ok=True)
            with file.open("a", encoding="utf-8") as stream:
                stream.write(f"{message}\n")
        self.git("add", ".")
        self.git("commit", "-q", "-m", message)

    def write(self, message: str, path: str, lines: list[str]):
        file = self.repository / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text("".join(lines), encoding="utf-8")
        self.commit(message)

    def problems(self) -> list[str]:
        return pull_request_check.problems(self.repository, "staging")

    def test_a_change_to_one_app_is_refused(self):
        for path in (IOS, ANDROID):
            with self.subTest(path=path):
                self.git("checkout", "-q", "-B", "change", "staging")
                self.commit("change one app", path)
                self.assertIn("change one app", self.problems()[-1])

    def test_a_change_that_keeps_the_apps_together_passes(self):
        for paths in ((IOS, ANDROID), (IOS, "mobile/features.json"), ("go/main.go",)):
            with self.subTest(paths=paths):
                self.git("checkout", "-q", "-B", "change", "staging")
                for path in paths:
                    self.commit(f"change {path}", path)
                self.assertEqual([], self.problems())

    def test_tests_are_not_shipped(self):
        for path in (
            "mobile/ios/core/Tests/Support/Server.swift",
            "mobile/android/core/tests/SessionTest.kt",
            "mobile/ios/core/fuzz/corpus/callback.txt",
        ):
            with self.subTest(path=path):
                self.git("checkout", "-q", "-B", "change", "staging")
                self.commit("test", path)
                self.assertEqual([], self.problems())

    def test_a_test_of_the_other_app_does_not_count_as_its_change(self):
        self.commit("change one app", IOS, "mobile/android/core/tests/SessionTest.kt")
        self.assertIn("change one app", self.problems()[-1])

    def test_the_line_covers_only_its_own_commit(self):
        self.commit("explained" + LINE, IOS)
        self.commit("not explained", IOS)
        self.commit("a test, with the line" + LINE, "mobile/ios/core/Tests/HomeTests.swift")
        found = self.problems()
        self.assertEqual(2, len(found), found)
        self.assertIn("not explained", found[1])

    def test_a_line_for_the_other_app_or_without_a_reason_does_not_count(self):
        for line in (LINE.replace("ios", "android"), "\n\nMobile-Parity: ios-only", "\n\nMobile-Parity: ios-only\nx"):
            with self.subTest(line=line):
                self.git("checkout", "-q", "-B", "change", "staging")
                self.commit("change" + line, IOS)
                self.assertTrue(self.problems())

    def test_changes_merged_from_the_base_are_not_part_of_the_pull_request(self):
        # The CI checkout is such a merge, also when both sides changed the same file.
        lines = [f"line {number}\n" for number in range(20)]
        self.git("checkout", "-q", "staging")
        self.write("a long file", IOS, lines)
        self.git("checkout", "-q", "-B", "change")
        self.write("change" + LINE, IOS, ["changed\n", *lines[1:]])
        self.git("checkout", "-q", "staging")
        self.write("change on staging", IOS, [*lines[:-1], "changed\n"])
        self.git("checkout", "-q", "change")
        self.git("merge", "-q", "--no-edit", "staging")
        self.assertEqual([], self.problems())

    def test_a_merge_that_drops_a_change_of_the_base_counts(self):
        self.commit("other", "README")
        self.git("checkout", "-q", "staging")
        self.commit("change on staging", ANDROID)
        self.git("checkout", "-q", "change")
        self.git("merge", "-q", "-s", "ours", "-m", "merge without the change", "staging")
        self.assertIn("merge without the change", self.problems()[-1])

    def test_a_file_moved_out_of_the_shipped_code_counts(self):
        self.git("checkout", "-q", "staging")
        self.commit("a view", IOS)
        self.git("checkout", "-q", "-B", "change")
        (self.repository / "mobile/ios/app/Tests").mkdir()
        self.git("mv", IOS, "mobile/ios/app/Tests/HomeView.swift")
        self.commit("move the view")
        self.assertIn("move the view", self.problems()[-1])

    def test_a_change_made_while_merging_counts(self):
        self.commit("change" + LINE, IOS)
        self.git("checkout", "-q", "staging")
        self.commit("other", "README")
        self.git("checkout", "-q", "change")
        self.git("merge", "-q", "--no-commit", "staging")
        self.commit("merge with an extra change", IOS)
        self.assertIn("merge with an extra change", self.problems()[-1])

    def test_an_unknown_base_is_refused(self):
        self.git("checkout", "-q", "--orphan", "unrelated")
        self.commit("start", "README")
        self.assertIn("no common commit", self.problems()[0])
        self.assertIn("no common commit", pull_request_check.problems(self.repository, "origin/gone")[0])


if __name__ == "__main__":
    unittest.main()
