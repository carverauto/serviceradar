#!/usr/bin/env python3
"""The "BazelCI Mobile" action tests mobile changes and costs server pull requests seconds."""

from __future__ import annotations

import os
from pathlib import Path
import subprocess
import tempfile
import unittest

import yaml


ROOT = Path(__file__).resolve().parents[2]


class MobileCiContractTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        config = yaml.safe_load((ROOT / "buildbuddy.yaml").read_text(encoding="utf-8"))
        cls.actions = {action["name"]: action for action in config["actions"]}
        cls.action = cls.actions["BazelCI Mobile"]
        cls.select, cls.test = (step["run"] for step in cls.action["steps"])

    def run_test_step(self, changed: bool, bazel_status: int = 0) -> tuple[int, list[str]]:
        """Run the test step with a stub `bazel`; return its exit status and the Bazel calls."""
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "mobile").mkdir()
            log, marker, bazel = root / "bazel.log", root / "skip", root / "bin/bazel"
            bazel.parent.mkdir()
            bazel.write_text(
                f'#!/bin/sh\necho "$(basename "$PWD") $*" >> "{log}"\n'
                f'case "$*" in *" test "*) exit {bazel_status};; esac\n',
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
        for bazel_status in (0, 3):
            with self.subTest(bazel_status=bazel_status):
                status, calls = self.run_test_step(changed=True, bazel_status=bazel_status)
                self.assertEqual(bazel_status, status)
                # A private output base, so BazelCI's idle server on the same runner stays warm.
                base = "mobile --output_base=/home/buildbuddy/output-base-mobile"
                self.assertEqual([f"{base} test --config=ci //...", f"{base} shutdown"], calls)


if __name__ == "__main__":
    unittest.main()
