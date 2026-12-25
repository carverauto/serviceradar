#!/usr/bin/env python3
"""CI tests every mobile change on both platforms and costs server pull requests seconds."""

from __future__ import annotations

import os
from pathlib import Path
import subprocess
import tempfile
import unittest

import yaml

from build.ci.detect_docs_only import github_filter_matches
from build.ci.select_integration_actions import MOBILE_PATHS


ROOT = Path(__file__).resolve().parents[2]


class MobileCiContractTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        config = yaml.safe_load((ROOT / "buildbuddy.yaml").read_text(encoding="utf-8"))
        cls.actions = {action["name"]: action for action in config["actions"]}
        cls.action = cls.actions["BazelCI Mobile"]
        cls.select, cls.test = (step["run"] for step in cls.action["steps"])

    def run_test_step(self, changed: bool, test_status: int = 0, check_status: int = 0) -> tuple[int, list[str]]:
        """Run the test step with a stub `bazel`; return its exit status and the Bazel calls."""
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "checkout"
            (root / "mobile").mkdir(parents=True)
            log, marker, bazel = root / "bazel.log", root / "skip", root / "bin/bazel"
            bazel.parent.mkdir()
            bazel.write_text(
                f'#!/bin/sh\necho "$(basename "$PWD") $*" >> "{log}"\n'
                f'case "$*" in *" test "*) exit {test_status};; *" run "*) exit {check_status};; esac\n',
                encoding="utf-8",
            )
            bazel.chmod(0o755)
            if not changed:
                marker.write_text("no mobile input\n", encoding="utf-8")
            result = subprocess.run(
                ["bash", "-eo", "pipefail", "-c", self.test],
                cwd=root,
                env={
                    **os.environ,
                    **self.action["env"],
                    "PATH": f"{bazel.parent}{os.pathsep}{os.environ.get('PATH', '')}",
                    "SERVICERADAR_SKIP_MARKER": str(marker),
                },
                capture_output=True,
                text=True,
                check=False,
            )
            calls = log.read_text(encoding="utf-8").splitlines() if log.exists() else []
            return result.returncode, calls

    def test_the_status_is_posted_on_every_staging_pull_request(self):
        self.assertEqual({"pull_request": {"branches": ["staging"]}}, self.action["triggers"])
        self.assertEqual("python3 build/ci/select_integration_actions.py --action mobile", self.select)

    def test_the_runner_is_interchangeable_with_the_unit_action(self):
        # An executor keeps one paused runner; a runner with other settings would evict it.
        for key in ("self_hosted", "pool", "container_image", "platform_properties", "resource_requests"):
            with self.subTest(setting=key):
                self.assertEqual(self.actions["BazelCI"][key], self.action[key])

    def test_a_change_without_mobile_input_never_starts_bazel(self):
        self.assertEqual((0, []), self.run_test_step(changed=False))

    def test_a_mobile_change_tests_the_module_and_reports_the_result(self):
        for test_status, check_status, expected in ((0, 0, 0), (3, 0, 3), (0, 1, 1)):
            with self.subTest(test_status=test_status, check_status=check_status):
                status, calls = self.run_test_step(True, test_status, check_status)
                self.assertEqual(expected, status)
                # A private output base, so BazelCI's idle server on the same runner stays warm.
                base = "mobile --output_base=/home/buildbuddy/output-base-mobile"
                self.assertEqual(
                    [
                        # Without the lock file mode, a stale lock is rewritten on the runner and passes.
                        f"{base} test --config=ci --lockfile_mode=error //...",
                        # Whether a pull request that changes one app only says why.
                        f"{base} run --config=ci --lockfile_mode=error //parity:pull_request_check"
                        " -- --base origin/staging",
                        f"{base} shutdown",
                        # ci_runner repeats the last command's startup options after the action, so
                        # the last command must use the default server in the repository root.
                        "checkout info workspace",
                    ],
                    calls,
                )

    def test_the_workflows_of_both_apps_run_for_the_same_source_trees(self):
        trees = [path for path in MOBILE_PATHS if path.endswith("/")]
        self.assertIn("mobile/", trees)
        for name in ("mobile-ios.yml", "mobile-android.yml"):
            workflow = yaml.safe_load((ROOT / ".github/workflows" / name).read_text(encoding="utf-8"))
            # YAML 1.1 reads the key `on` as true.
            paths = workflow[True]["pull_request"]["paths"]
            for tree in trees:
                with self.subTest(workflow=name, tree=tree):
                    self.assertTrue(github_filter_matches(paths, f"{tree}changed.json"))

    def test_the_flutter_workflow_runs_for_its_sources_and_the_shared_fixtures(self):
        workflow = yaml.safe_load((ROOT / ".github/workflows/mobile-flutter.yml").read_text(encoding="utf-8"))
        paths = workflow[True]["pull_request"]["paths"]
        for changed in ("mobile/flutter/lib/main.dart", "contracts/mobile/query_interfaces.json"):
            with self.subTest(changed=changed):
                self.assertTrue(github_filter_matches(paths, changed))
        self.assertFalse(github_filter_matches(paths, "elixir/web-ng/mix.exs"))


if __name__ == "__main__":
    unittest.main()
